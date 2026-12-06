/*
 * ndef.h -- NDEF messages as tags keep them (2026-12-06, PLAN W4): plain C, no allocation, for corenfc_server's NDEF
 * reader sessions and a host test (work/test/ndef_test.c). From the NFC Forum's public specifications: the NDEF
 * record layout, the Type 2 tag's capability container and TLVs, the Type 3 tag's attribute block, the Type 4 tag's
 * capability container file.
 */
#ifndef HAKIOS_NDEF_H
#define HAKIOS_NDEF_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/* results (negative: what is wrong) */
#define NDEF_OK          0
#define NDEF_NONE       -1      /* no NDEF message on the tag (an empty one is NDEF_OK with length 0) */
#define NDEF_BAD        -2      /* the bytes do not follow the format */
#define NDEF_SHORT      -3      /* the message runs past the bytes given: read more (see *need) */
#define NDEF_TOO_MANY   -4      /* more records than room for them */
#define NDEF_CHUNKED    -5      /* (no longer returned: chunked records are taken, each chunk a record) */
#define NDEF_EMPTY      -6      /* Type 4: NLEN 0 -- formatted for NDEF, no message (not the same as NDEF_NONE) */

/* the TNF values */
#define NDEF_TNF_EMPTY      0
#define NDEF_TNF_WELL_KNOWN 1
#define NDEF_TNF_MEDIA      2
#define NDEF_TNF_URI        3
#define NDEF_TNF_EXTERNAL   4
#define NDEF_TNF_UNKNOWN    5
#define NDEF_TNF_UNCHANGED  6

struct ndef_record {
	uint8_t tnf;
	bool mb, me;
	const uint8_t *type;            /* pointers into the message given */
	uint8_t type_len;
	const uint8_t *id;
	uint8_t id_len;
	const uint8_t *payload;
	uint32_t payload_len;
};

/* An NDEF message's records: the count (>= 1), or a negative result. An empty buffer is NDEF_BAD (an empty message on
 * a tag is one record of TNF empty: 0xD0 0x00 0x00). A chunked record comes as its chunks, one record each (the first
 * with CF and the type, then TNF 6 ones; CoreNFC joins them); its chain must end before the message does. */
int ndef_parse(const uint8_t *msg, size_t len, struct ndef_record *out, int max);

/* Type 2 (NTAG, MIFARE Ultralight): page 3, the capability container. Its data area's size in bytes, and whether it
 * may be read (CC3's high nibble 0) and written (its low nibble 0). NDEF_NONE without the NDEF magic 0xE1. The caller
 * caps what it reads at data_bytes (lock / memory control areas inside the data area are not taken out: NTAG21x and
 * Ultralight keep theirs after it). */
int ndef_t2t_cc(const uint8_t cc[4], size_t *data_bytes, bool *readable, bool *writable);

/* Type 2: the data area (from page 4) as far as read: the NDEF message's offset and length. NDEF_SHORT with *need =
 * the bytes from page 4 that hold the whole message; NDEF_NONE at a terminator TLV or the end without one. */
int ndef_t2t_find(const uint8_t *data, size_t len, size_t *off, size_t *msg_len, size_t *need);

/* Type 2: the NDEF message's bytes copied to OUT (at most CAP), the areas the Lock Control and Memory Control TLVs
 * reserve inside the data area left out (a tag that keeps its dynamic lock bytes or a reserved area among its data --
 * NTAG21x / Ultralight keep theirs after it). DATA is the data area from page 4 as far as read. NDEF_OK with *out_len
 * (0: an empty message), NDEF_SHORT with *need = the bytes from page 4 needed, NDEF_NONE, or NDEF_BAD (also when the
 * message does not fit CAP). */
int ndef_t2t_message(const uint8_t *data, size_t len, uint8_t *out, size_t cap, size_t *out_len, size_t *need);

/* Type 3 (FeliCa, system 0x12FC): block 0 of service 0x000B, the attribute information block. */
struct ndef_t3t_attr {
	uint8_t version, nbr, nbw;      /* blocks per read / per write command */
	uint16_t nmaxb;                 /* blocks the NDEF area has */
	bool writing, writable;         /* WriteF 0x0F = a write was left unfinished; RWFlag 0x01 = read/write */
	uint32_t ln;                    /* the NDEF message's length in bytes (it starts at block 1) */
};
int ndef_t3t_attr(const uint8_t blk[16], struct ndef_t3t_attr *out);

/* Type 4 (ISO-DEP, application D2760000850101): the capability container file (E103). */
struct ndef_t4t_cc {
	uint8_t version;                /* mapping version: 0x20 (2.0) or 0x30 (3.0) */
	uint16_t mle, mlc;              /* most bytes a READ BINARY may return / an UPDATE BINARY may carry */
	uint16_t file_id;               /* the NDEF file's identifier */
	uint32_t max_size;              /* its size (including the 2- or 4-byte length in front) */
	bool extended;                  /* NDEF file control TLV 0x06: the length in front has 4 bytes (ENLEN) */
	bool readable, writable;        /* read access 0x00 / write access 0x00 */
};
int ndef_t4t_cc(const uint8_t *cc, size_t len, struct ndef_t4t_cc *out);

/* Type 4: the NDEF file's first bytes -> the message's length (NLEN, or ENLEN when extended); NDEF_EMPTY for 0,
 * NDEF_BAD past the file's max_size (or NLEN 0xFFFF, reserved). */
int ndef_t4t_nlen(const uint8_t *head, size_t len, bool extended, uint32_t max_size, uint32_t *msg_len);

#endif
