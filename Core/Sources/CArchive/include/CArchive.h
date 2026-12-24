/* The parts of macOS's own libarchive that Pleat calls. The library ships with the
 * system, but its headers are not in the SDK. Signatures: libarchive 3.7, archive.h. */
#ifndef CARCHIVE_H
#define CARCHIVE_H
#include <sys/types.h>
#include <stdint.h>
#include <time.h>

struct archive;
struct archive_entry;

#define ARCHIVE_EOF 1
#define ARCHIVE_OK 0
#define ARCHIVE_WARN (-20)

typedef ssize_t (*archive_read_cb)(struct archive *, void *ctx, const void **buffer);

struct archive *archive_read_new(void);
int archive_read_support_filter_all(struct archive *);
int archive_read_support_format_all(struct archive *);
int archive_read_support_format_raw(struct archive *);
int archive_read_support_format_tar(struct archive *);
int archive_read_add_passphrase(struct archive *, const char *);
int archive_read_open_filename(struct archive *, const char *, size_t block);
int archive_read_open(struct archive *, void *ctx, void *open, archive_read_cb, void *close);
int archive_read_next_header(struct archive *, struct archive_entry **);
int archive_read_data_block(struct archive *, const void **buffer, size_t *, int64_t *offset);
int archive_read_has_encrypted_entries(struct archive *);
int archive_read_free(struct archive *);
int archive_format(struct archive *);
const char *archive_error_string(struct archive *);
int archive_filter_code(struct archive *, int);
int64_t archive_filter_bytes(struct archive *, int);

const char *archive_entry_pathname(struct archive_entry *);
const char *archive_entry_pathname_utf8(struct archive_entry *);
const char *archive_entry_symlink(struct archive_entry *);
const char *archive_entry_symlink_utf8(struct archive_entry *);
const char *archive_entry_hardlink(struct archive_entry *);
const char *archive_entry_hardlink_utf8(struct archive_entry *);
mode_t archive_entry_filetype(struct archive_entry *);
mode_t archive_entry_perm(struct archive_entry *);
int archive_entry_mtime_is_set(struct archive_entry *);
time_t archive_entry_mtime(struct archive_entry *);
long archive_entry_mtime_nsec(struct archive_entry *);
int archive_entry_size_is_set(struct archive_entry *);
int64_t archive_entry_size(struct archive_entry *);
int archive_entry_is_encrypted(struct archive_entry *);
const void *archive_entry_mac_metadata(struct archive_entry *, size_t *);
#endif
