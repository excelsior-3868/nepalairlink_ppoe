# golden-jobs: the OLT/CPE sync scripts on a cron, run inside the NMS network namespace
# (compose: network_mode: service:nms) so they reach the DB and the OLTs through the NMS tunnel.
# Build context is the repo root:  docker build -f docker/jobs/Dockerfile .
# Python 3.12 on purpose: the scripts use telnetlib, which Python 3.13+ removed.
FROM python:3.12-slim

ARG SUPERCRONIC_VERSION=v0.2.52
ARG SUPERCRONIC_SHA256=e618162b8c48b42027460defcfebf68349011c99c65e263a9965623a035be48f
ADD --checksum=sha256:${SUPERCRONIC_SHA256} \
    https://github.com/aptible/supercronic/releases/download/${SUPERCRONIC_VERSION}/supercronic-linux-amd64 \
    /usr/local/bin/supercronic
RUN chmod 0755 /usr/local/bin/supercronic \
    && echo "${SUPERCRONIC_SHA256}  /usr/local/bin/supercronic" | sha256sum -c -

COPY docker/jobs/requirements.txt /tmp/requirements.txt
RUN pip install --no-cache-dir -r /tmp/requirements.txt && rm /tmp/requirements.txt

WORKDIR /jobs
COPY correlate_cpe_serials.py scripts/sync_ont_optical.py /jobs/
COPY docker/jobs/crontab /jobs/crontab

ENV GOLDEN_JOBS_IN_NMS_NETNS=1 TZ=Asia/Kathmandu PYTHONUNBUFFERED=1
CMD ["supercronic", "/jobs/crontab"]
