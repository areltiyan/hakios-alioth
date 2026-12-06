/*
 * ndef.c -- see ndef.h (2026-12-06, PLAN W4). Every length is checked against what was given before it is used.
 */
#include "ndef.h"

int
ndef_parse(const uint8_t *msg, size_t len, struct ndef_record *out, int max)
{
	size_t at = 0;
	int n = 0;
	bool chained = false;                    /* inside a chunked record's chain */

	if (msg == NULL || len == 0) {
		return NDEF_BAD;
	}
	while (at < len) {
		uint8_t h = msg[at++], type_len, id_len = 0;
		uint32_t payload_len;
		struct ndef_record r;

		if ((n == 0) != ((h & 0x80) != 0)) {
			return NDEF_BAD;                /* MB on the first record and on no other */
		}
		if ((h & 0x07) == 7 || (((h & 0x07) == NDEF_TNF_UNCHANGED) != chained)) {
			return NDEF_BAD;                /* 7 is reserved; unchanged exactly for a chain's middle and last chunks */
		}
		if (chained && (h & 0x08)) {
			return NDEF_BAD;                /* a later chunk has no ID */
		}
		if (at >= len) {
			return NDEF_BAD;
		}
		type_len = msg[at++];
		if (h & 0x10) {
			if (at >= len) {
				return NDEF_BAD;
			}
			payload_len = msg[at++];
		} else {
			if (len - at < 4) {
				return NDEF_BAD;
			}
			payload_len = (uint32_t)msg[at] << 24 | (uint32_t)msg[at + 1] << 16 | (uint32_t)msg[at + 2] << 8 |
			    msg[at + 3];
			at += 4;
		}
		if (h & 0x08) {
			if (at >= len) {
				return NDEF_BAD;
			}
			id_len = msg[at++];
		}
		if ((h & 0x07) == NDEF_TNF_EMPTY && (type_len != 0 || id_len != 0 || payload_len != 0)) {
			return NDEF_BAD;
		}
		if (((h & 0x07) == NDEF_TNF_UNKNOWN || (h & 0x07) == NDEF_TNF_UNCHANGED) && type_len != 0) {
			return NDEF_BAD;                /* no type for unknown, none for a later chunk */
		}
		if ((h & 0x07) == NDEF_TNF_EMPTY && (h & 0x20)) {
			return NDEF_BAD;
		}
		if (len - at < (size_t)type_len + id_len || len - at - type_len - id_len < payload_len) {
			return NDEF_BAD;
		}
		r.tnf = h & 0x07;
		r.mb = (h & 0x80) != 0;
		r.me = (h & 0x40) != 0;
		r.type = msg + at;
		r.type_len = type_len;
		at += type_len;
		r.id = msg + at;
		r.id_len = id_len;
		at += id_len;
		r.payload = msg + at;
		r.payload_len = payload_len;
		at += payload_len;
		if (n >= max) {
			return NDEF_TOO_MANY;
		}
		out[n++] = r;
		chained = (h & 0x20) != 0;
		if (r.me) {
			return at == len && !chained ? n : NDEF_BAD;  /* nothing after the last record; no chain left open */
		}
	}
	return NDEF_BAD;                        /* the end came before a record with ME */
}

int
ndef_t2t_cc(const uint8_t cc[4], size_t *data_bytes, bool *readable, bool *writable)
{
	if (cc[0] != 0xE1) {
		return NDEF_NONE;
	}
	if ((cc[1] >> 4) != 1) {
		return NDEF_BAD;                /* a major version this reader does not know */
	}
	*data_bytes = (size_t)cc[2] * 8;
	*readable = (cc[3] & 0xF0) == 0;
	*writable = *readable && (cc[3] & 0x0F) == 0;
	return NDEF_OK;
}

int
ndef_t2t_find(const uint8_t *data, size_t len, size_t *off, size_t *msg_len, size_t *need)
{
	size_t at = 0;

	*need = 0;
	while (at < len) {
		uint8_t t = data[at];
		size_t l;

		if (t == 0x00) {                /* NULL TLV: one byte */
			at++;
			continue;
		}
		if (t == 0xFE) {                /* terminator */
			return NDEF_NONE;
		}
		if (at + 1 >= len) {
			*need = at + 2;
			return NDEF_SHORT;
		}
		if (data[at + 1] == 0xFF) {
			if (at + 3 >= len) {
				*need = at + 4;
				return NDEF_SHORT;
			}
			l = (size_t)data[at + 2] << 8 | data[at + 3];
			at += 4;
		} else {
			l = data[at + 1];
			at += 2;
		}
		if (t == 0x03) {                /* NDEF message */
			*off = at;
			*msg_len = l;
			if (len - at < l) {
				*need = at + l;
				return NDEF_SHORT;
			}
			return NDEF_OK;
		}
		if (t != 0x01 && t != 0x02 && t != 0xFD) {
			return NDEF_BAD;        /* lock control, memory control, proprietary: skipped; nothing else is known */
		}
		if (len - at < l) {
			*need = at + l;
			return NDEF_SHORT;
		}
		at += l;
	}
	return NDEF_NONE;
}

/* a Lock / Memory Control TLV's value: the area it reserves, as offsets in the data area (from page 4) */
static void
t2t_control_area(const uint8_t v[3], int lock, size_t *start, size_t *size)
{
	size_t page = v[0] >> 4, offset = v[0] & 0x0f, bytes_per_page = (size_t)1 << (v[2] & 0x0f);
	size_t addr = page * bytes_per_page + offset;   /* from the tag's byte 0 */

	*size = lock ? ((size_t)(v[1] == 0 ? 256 : v[1]) + 7) / 8 : (size_t)(v[1] == 0 ? 256 : v[1]);
	*start = addr >= 16 ? addr - 16 : 0;
	if (addr < 16) {
		*size = addr + *size > 16 ? addr + *size - 16 : 0;
	}
}

int
ndef_t2t_message(const uint8_t *data, size_t len, uint8_t *out, size_t cap, size_t *out_len, size_t *need)
{
	size_t at = 0, rs[8], rn[8];
	int areas = 0;

	*need = 0;
	*out_len = 0;
	while (at < len) {
		uint8_t t = data[at];
		size_t l;

		if (t == 0x00) {
			at++;
			continue;
		}
		if (t == 0xFE) {
			return NDEF_NONE;
		}
		if (at + 1 >= len) {
			*need = at + 2;
			return NDEF_SHORT;
		}
		if (data[at + 1] == 0xFF) {
			if (at + 3 >= len) {
				*need = at + 4;
				return NDEF_SHORT;
			}
			l = (size_t)data[at + 2] << 8 | data[at + 3];
			at += 4;
		} else {
			l = data[at + 1];
			at += 2;
		}
		if (t == 0x01 || t == 0x02) {
			if (l != 3) {
				return NDEF_BAD;
			}
			if (len - at < 3) {
				*need = at + 3;
				return NDEF_SHORT;
			}
			if (areas < 8) {
				t2t_control_area(data + at, t == 0x01, &rs[areas], &rn[areas]);
				areas++;
			}
			at += 3;
			continue;
		}
		if (t == 0xFD) {
			if (len - at < l) {
				*need = at + l;
				return NDEF_SHORT;
			}
			at += l;
			continue;
		}
		if (t != 0x03) {
			return NDEF_BAD;
		}
		/* the message: l bytes from `at', the reserved areas skipped */
		if (l > cap) {
			return NDEF_BAD;
		}
		for (size_t i = at, got = 0; got < l; i++) {
			int reserved = 0;

			for (int k = 0; k < areas && !reserved; k++) {
				reserved = i >= rs[k] && i - rs[k] < rn[k];
			}
			if (i >= len) {
				*need = i + (l - got);
				return NDEF_SHORT;
			}
			if (!reserved) {
				out[got++] = data[i];
			}
		}
		*out_len = l;
		return NDEF_OK;
	}
	return NDEF_NONE;
}

int
ndef_t3t_attr(const uint8_t blk[16], struct ndef_t3t_attr *out)
{
	unsigned int sum = 0;

	for (int i = 0; i < 14; i++) {
		sum += blk[i];
	}
	if ((sum & 0xFFFF) != ((unsigned int)blk[14] << 8 | blk[15])) {
		return NDEF_BAD;
	}
	if ((blk[0] >> 4) != 1) {
		return NDEF_BAD;
	}
	out->version = blk[0];
	out->nbr = blk[1];
	out->nbw = blk[2];
	out->nmaxb = (uint16_t)(blk[3] << 8 | blk[4]);
	out->writing = blk[9] == 0x0F;
	out->writable = blk[10] == 0x01;
	out->ln = (uint32_t)blk[11] << 16 | (uint32_t)blk[12] << 8 | blk[13];
	if (out->nbr == 0 || out->ln > (uint32_t)out->nmaxb * 16) {
		return NDEF_BAD;
	}
	return NDEF_OK;
}

int
ndef_t4t_cc(const uint8_t *cc, size_t len, struct ndef_t4t_cc *out)
{
	size_t cclen;

	if (len < 15) {
		return NDEF_BAD;
	}
	cclen = (size_t)cc[0] << 8 | cc[1];
	if (cclen < 15 || cclen > len) {
		return NDEF_BAD;
	}
	out->version = cc[2];
	if ((out->version >> 4) < 1 || (out->version >> 4) > 3) {     /* 1.0 (older tags), 2.0, 3.0 */
		return NDEF_BAD;
	}
	out->mle = (uint16_t)(cc[3] << 8 | cc[4]);
	out->mlc = (uint16_t)(cc[5] << 8 | cc[6]);
	if (cc[7] == 0x04 && cc[8] == 0x06) {
		out->extended = false;
		out->file_id = (uint16_t)(cc[9] << 8 | cc[10]);
		out->max_size = (uint32_t)cc[11] << 8 | cc[12];
		out->readable = cc[13] == 0x00;
		out->writable = cc[14] == 0x00;
	} else if (cc[7] == 0x06 && cc[8] == 0x08 && cclen >= 17) {
		out->extended = true;
		out->file_id = (uint16_t)(cc[9] << 8 | cc[10]);
		out->max_size = (uint32_t)cc[11] << 24 | (uint32_t)cc[12] << 16 | (uint32_t)cc[13] << 8 | cc[14];
		out->readable = cc[15] == 0x00;
		out->writable = cc[16] == 0x00;
	} else {
		return NDEF_BAD;
	}
	if (out->max_size < (out->extended ? 5u : 3u)) {
		return NDEF_BAD;
	}
	if (out->mle < 0x000F || out->file_id == 0x0000 || out->file_id == 0xE102 || out->file_id == 0xE103 ||
	    out->file_id == 0x3F00 || out->file_id == 0x3FFF || out->file_id == 0xFFFF) {
		return NDEF_BAD;
	}
	return NDEF_OK;
}

int
ndef_t4t_nlen(const uint8_t *head, size_t len, bool extended, uint32_t max_size, uint32_t *msg_len)
{
	if (len < (extended ? 4u : 2u)) {
		return NDEF_SHORT;
	}
	*msg_len = extended ? (uint32_t)head[0] << 24 | (uint32_t)head[1] << 16 | (uint32_t)head[2] << 8 | head[3] :
	    (uint32_t)head[0] << 8 | head[1];
	if (*msg_len == 0) {
		return NDEF_EMPTY;
	}
	if ((!extended && *msg_len == 0xFFFF) || max_size < (extended ? 4u : 2u) ||
	    *msg_len > max_size - (extended ? 4u : 2u)) {
		return NDEF_BAD;
	}
	return NDEF_OK;
}
