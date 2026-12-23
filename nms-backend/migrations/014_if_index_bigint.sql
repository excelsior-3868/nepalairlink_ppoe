-- Migration 014: SNMP interface indexes go up to 2^32-1. Huawei OLTs use values above 2^31, which do not fit a
-- signed INT, so none of their interfaces could be stored. Widening only: existing values are unchanged.

ALTER TABLE interfaces MODIFY COLUMN if_index BIGINT NOT NULL;
