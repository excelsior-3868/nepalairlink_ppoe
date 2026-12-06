package olt

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"regexp"
	"strings"
	"sync"
	"time"
)

// TelnetConfig mirrors SSHConfig for OLTs that only offer Telnet. There is no host key to pin;
// the credentials cross the network in clear text, so this is meant for a private/VPN path only.
type TelnetConfig struct {
	Addr     string
	User     string
	Pass     string
	Timeout  time.Duration
	ReadOnly bool
	// EnterSteps replaces the Huawei enable/config sequence run after login (nil keeps it).
	EnterSteps []string
	// DropLogLines hides unsolicited timestamped log lines (HSGQ) so they cannot hide the prompt or pollute output.
	DropLogLines bool
}

const (
	telIAC  = 255
	telDONT = 254
	telDO   = 253
	telWONT = 252
	telWILL = 251
	telSB   = 250
	telSE   = 240
)

// errTelnetRejected is returned when the OLT sends the login prompt again after credentials were sent.
var errTelnetRejected = errors.New("telnet login rejected: wrong username or password")

// errTelnetLocked is returned when the OLT refuses logins because of too many failed attempts.
var errTelnetLocked = errors.New("telnet login locked by OLT")

const (
	// After a rejected login the same credentials are not tried again for this long, and after an OLT
	// lockout the OLT is left alone for the longer one, so repeated polls cannot extend the lockout.
	telnetRejectCooldown = 2 * time.Minute
	telnetLockCooldown   = 10 * time.Minute

	// The OLTs sit behind a VPN that can stall for several seconds, so a TCP connect gets a long
	// timeout and a few retries. Only the connect is retried here; once a TCP session exists the
	// login path above decides what to retry, so a flaky link cannot pile up failed logins.
	dialTimeout  = 20 * time.Second
	dialAttempts = 3
	dialRetryGap = 2 * time.Second
)

var (
	userPromptRe = regexp.MustCompile(`(?i)(user\s?name|login)\s*:\s*$`)
	passPromptRe = regexp.MustCompile(`(?i)pass(word)?\s*:\s*$`)
	loginFailRe  = regexp.MustCompile(`(?i)(invalid|incorrect|failed|denied|upper limit|locked)`)
	loginLockRe  = regexp.MustCompile(`(?i)(upper limit|locked)`)
)

type lockedWriter struct {
	mu sync.Mutex
	w  io.Writer
}

func (l *lockedWriter) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.w.Write(p)
}

// telnetReader strips IAC sequences and refuses every option except ECHO/SGA, which the server must own.
type telnetReader struct {
	r io.Reader
	w io.Writer
}

func (t *telnetReader) Read(p []byte) (int, error) {
	buf := make([]byte, len(p))
	for {
		n, err := t.r.Read(buf)
		out := 0
		for i := 0; i < n; i++ {
			b := buf[i]
			if b != telIAC {
				p[out] = b
				out++
				continue
			}
			if i+1 >= n {
				break
			}
			cmd := buf[i+1]
			switch cmd {
			case telIAC:
				p[out] = telIAC
				out++
				i++
			case telDO, telDONT, telWILL, telWONT:
				if i+2 >= n {
					i = n
					break
				}
				opt := buf[i+2]
				var reply byte
				switch cmd {
				case telDO:
					reply = telWONT
				case telWILL:
					reply = telDONT
					if opt == 1 || opt == 3 {
						reply = telDO
					}
				default:
					reply = 0
				}
				if reply != 0 {
					t.w.Write([]byte{telIAC, reply, opt})
				}
				i += 2
			case telSB:
				j := i + 2
				for j+1 < n && !(buf[j] == telIAC && buf[j+1] == telSE) {
					j++
				}
				i = j + 1
			default:
				i++
			}
		}
		if out > 0 || err != nil {
			return out, err
		}
	}
}

var (
	cooldownMu sync.Mutex
	cooldowns  = map[string]time.Time{} // key -> time until which no login is attempted
)

func cooldownKeys(c TelnetConfig) (lockKey, credKey string) {
	return "lock|" + c.Addr, "cred|" + c.Addr + "|" + c.User + "|" + c.Pass
}

func inCooldown(key string) (time.Time, bool) {
	cooldownMu.Lock()
	defer cooldownMu.Unlock()
	until, ok := cooldowns[key]
	if ok && !time.Now().Before(until) {
		delete(cooldowns, key)
		return time.Time{}, false
	}
	return until, ok
}

func setCooldown(key string, d time.Duration) {
	cooldownMu.Lock()
	cooldowns[key] = time.Now().Add(d)
	cooldownMu.Unlock()
}

// nstZone is Nepal Standard Time; a fixed zone so it works without tzdata in the container.
var nstZone = time.FixedZone("NST", 5*3600+45*60)

// DialTelnet logs in over Telnet and returns the same executor the SSH driver produces.
// A failed login is never retried: every attempt counts toward the OLT's lockout. After a rejection or
// a lockout the OLT is not contacted again until a cooldown passes (a changed password is tried at once).
func DialTelnet(ctx context.Context, c TelnetConfig) (*SSHExec, error) {
	lockKey, credKey := cooldownKeys(c)
	for _, k := range []string{lockKey, credKey} {
		if until, ok := inCooldown(k); ok {
			return nil, fmt.Errorf("telnet login to %s suppressed until %s NST after a previous failure; check the OLT credentials or wait for its lockout to clear",
				c.Addr, until.In(nstZone).Format("15:04:05"))
		}
	}
	e, err := dialTelnetOnce(ctx, c)
	switch {
	case errors.Is(err, errTelnetLocked):
		setCooldown(lockKey, telnetLockCooldown)
	case errors.Is(err, errTelnetRejected):
		setCooldown(credKey, telnetRejectCooldown)
	}
	return e, err
}

// dialTCPRetry opens a TCP connection, retrying timeouts and other connect errors.
func dialTCPRetry(ctx context.Context, addr string) (net.Conn, error) {
	d := net.Dialer{Timeout: dialTimeout}
	var err error
	for attempt := 0; attempt < dialAttempts; attempt++ {
		if attempt > 0 {
			select {
			case <-ctx.Done():
				return nil, ctx.Err()
			case <-time.After(dialRetryGap):
			}
		}
		var conn net.Conn
		if conn, err = d.DialContext(ctx, "tcp", addr); err == nil {
			return conn, nil
		}
		if ctx.Err() != nil {
			return nil, err
		}
	}
	return nil, fmt.Errorf("after %d attempts: %w", dialAttempts, err)
}

func dialTelnetOnce(ctx context.Context, c TelnetConfig) (*SSHExec, error) {
	if c.Timeout == 0 {
		c.Timeout = 30 * time.Second
	}
	conn, err := dialTCPRetry(ctx, c.Addr)
	if err != nil {
		return nil, err
	}
	w := &lockedWriter{w: conn}
	e := &SSHExec{conn: conn, stdin: w, timeout: c.Timeout, dropLogLines: c.DropLogLines, wake: make(chan struct{}, 1), done: make(chan struct{})}
	go e.readLoop(&telnetReader{r: conn, w: w})

	if err := e.telnetLogin(ctx, c); err != nil {
		conn.Close()
		return nil, err
	}
	if c.EnterSteps != nil {
		if _, err := e.expectPrompt(ctx, ""); err != nil {
			e.Close()
			return nil, fmt.Errorf("waiting for login prompt: %w", err)
		}
		if err := e.enterSteps(ctx, c.EnterSteps); err != nil {
			return nil, err
		}
		return e, nil
	}
	if err := e.enterMode(ctx, c.ReadOnly); err != nil {
		return nil, err
	}
	return e, nil
}

func (e *SSHExec) telnetLogin(ctx context.Context, c TelnetConfig) error {
	deadline := time.Now().Add(e.timeout)
	sentUser, sentPass := 0, false
	for {
		cur := e.snapshot()
		trimmed := strings.TrimRight(cur, " \r\n\x07")
		switch {
		case sentUser > 0 && loginLockRe.MatchString(cur):
			// checked before the prompts: a locked OLT prints this and then re-asks for the user name
			return fmt.Errorf("%w: %s", errTelnetLocked, lastOLTText(cur))
		case promptRe.MatchString(cur):
			select {
			case <-time.After(150 * time.Millisecond):
			case <-ctx.Done():
				return ctx.Err()
			}
			if e.snapshot() == cur {
				return nil // leave the prompt buffered for enterMode
			}
		case passPromptRe.MatchString(trimmed):
			if sentPass {
				return fmt.Errorf("%w (OLT said: %q)", errTelnetRejected, lastOLTText(cur))
			}
			sentPass = true
			e.reset()
			if err := e.send(c.Pass + "\r\n"); err != nil {
				return err
			}
		case userPromptRe.MatchString(trimmed):
			if sentUser > 0 && sentPass {
				return fmt.Errorf("%w (OLT said: %q)", errTelnetRejected, lastOLTText(cur))
			}
			sentUser++
			e.reset()
			if err := e.send(c.User + "\r\n"); err != nil {
				return err
			}
		case sentPass && loginFailRe.MatchString(cur):
			return fmt.Errorf("telnet login failed: %s", strings.TrimSpace(cur))
		}
		select {
		case <-e.wake:
		case <-time.After(100 * time.Millisecond):
		case <-e.done:
			return io.EOF
		case <-ctx.Done():
			return ctx.Err()
		}
		if time.Now().After(deadline) {
			return errors.New("timeout waiting for telnet login prompt")
		}
	}
}

// lastOLTText trims the OLT's login output to the last few hundred characters so a rejection says why.
func lastOLTText(s string) string {
	s = strings.TrimSpace(s)
	if len(s) > 300 {
		s = s[len(s)-300:]
	}
	return s
}
