#define _POSIX_C_SOURCE 200809L

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define SHA1_DIGEST_SIZE 20
#define SHA1_BLOCK_SIZE 64
#define MAX_SECRET_TEXT 512
#define MAX_SECRET_KEY 256

static void secure_zero(void *ptr, size_t len) {
    volatile unsigned char *p = (volatile unsigned char *)ptr;
    while (len--) {
        *p++ = 0;
    }
}

static uint32_t rol32(uint32_t v, unsigned int bits) {
    return (v << bits) | (v >> (32U - bits));
}

static uint32_t read_be32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) |
           ((uint32_t)p[1] << 16) |
           ((uint32_t)p[2] << 8) |
           ((uint32_t)p[3]);
}

static void write_be32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v >> 24);
    p[1] = (uint8_t)(v >> 16);
    p[2] = (uint8_t)(v >> 8);
    p[3] = (uint8_t)(v);
}

static void write_be64(uint8_t *p, uint64_t v) {
    p[0] = (uint8_t)(v >> 56);
    p[1] = (uint8_t)(v >> 48);
    p[2] = (uint8_t)(v >> 40);
    p[3] = (uint8_t)(v >> 32);
    p[4] = (uint8_t)(v >> 24);
    p[5] = (uint8_t)(v >> 16);
    p[6] = (uint8_t)(v >> 8);
    p[7] = (uint8_t)(v);
}

typedef struct {
    uint32_t state[5];
    uint64_t count;
    uint8_t buffer[SHA1_BLOCK_SIZE];
} sha1_ctx;

static void sha1_transform(uint32_t state[5], const uint8_t block[SHA1_BLOCK_SIZE]) {
    uint32_t w[80];
    uint32_t a, b, c, d, e;

    for (size_t i = 0; i < 16; i++) {
        w[i] = read_be32(block + i * 4);
    }
    for (size_t i = 16; i < 80; i++) {
        w[i] = rol32(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1);
    }

    a = state[0];
    b = state[1];
    c = state[2];
    d = state[3];
    e = state[4];

    for (size_t i = 0; i < 80; i++) {
        uint32_t f, k, temp;
        if (i < 20) {
            f = (b & c) | ((~b) & d);
            k = 0x5A827999U;
        } else if (i < 40) {
            f = b ^ c ^ d;
            k = 0x6ED9EBA1U;
        } else if (i < 60) {
            f = (b & c) | (b & d) | (c & d);
            k = 0x8F1BBCDCU;
        } else {
            f = b ^ c ^ d;
            k = 0xCA62C1D6U;
        }
        temp = rol32(a, 5) + f + e + k + w[i];
        e = d;
        d = c;
        c = rol32(b, 30);
        b = a;
        a = temp;
    }

    state[0] += a;
    state[1] += b;
    state[2] += c;
    state[3] += d;
    state[4] += e;

    secure_zero(w, sizeof(w));
}

static void sha1_init(sha1_ctx *ctx) {
    ctx->state[0] = 0x67452301U;
    ctx->state[1] = 0xEFCDAB89U;
    ctx->state[2] = 0x98BADCFEU;
    ctx->state[3] = 0x10325476U;
    ctx->state[4] = 0xC3D2E1F0U;
    ctx->count = 0;
    memset(ctx->buffer, 0, sizeof(ctx->buffer));
}

static void sha1_update(sha1_ctx *ctx, const uint8_t *data, size_t len) {
    size_t idx = (size_t)(ctx->count % SHA1_BLOCK_SIZE);
    ctx->count += (uint64_t)len;

    if (idx > 0 && idx + len >= SHA1_BLOCK_SIZE) {
        size_t part = SHA1_BLOCK_SIZE - idx;
        memcpy(ctx->buffer + idx, data, part);
        sha1_transform(ctx->state, ctx->buffer);
        data += part;
        len -= part;
        idx = 0;
    }

    while (len >= SHA1_BLOCK_SIZE) {
        sha1_transform(ctx->state, data);
        data += SHA1_BLOCK_SIZE;
        len -= SHA1_BLOCK_SIZE;
    }

    if (len > 0) {
        memcpy(ctx->buffer + idx, data, len);
    }
}

static void sha1_final(sha1_ctx *ctx, uint8_t digest[SHA1_DIGEST_SIZE]) {
    uint8_t final_len[8];
    uint8_t pad = 0x80;
    uint8_t zero = 0x00;

    write_be64(final_len, ctx->count * 8ULL);
    sha1_update(ctx, &pad, 1);
    while ((ctx->count % SHA1_BLOCK_SIZE) != 56) {
        sha1_update(ctx, &zero, 1);
    }
    sha1_update(ctx, final_len, sizeof(final_len));

    for (size_t i = 0; i < 5; i++) {
        write_be32(digest + i * 4, ctx->state[i]);
    }

    secure_zero(ctx, sizeof(*ctx));
}

static void hmac_sha1(const uint8_t *key, size_t key_len,
                      const uint8_t *data, size_t data_len,
                      uint8_t out[SHA1_DIGEST_SIZE]) {
    uint8_t k_pad[SHA1_BLOCK_SIZE];
    uint8_t key_hash[SHA1_DIGEST_SIZE];
    uint8_t inner_hash[SHA1_DIGEST_SIZE];
    sha1_ctx ctx;

    if (key_len > SHA1_BLOCK_SIZE) {
        sha1_init(&ctx);
        sha1_update(&ctx, key, key_len);
        sha1_final(&ctx, key_hash);
        key = key_hash;
        key_len = SHA1_DIGEST_SIZE;
    }

    memset(k_pad, 0, sizeof(k_pad));
    memcpy(k_pad, key, key_len);
    for (size_t i = 0; i < SHA1_BLOCK_SIZE; i++) {
        k_pad[i] ^= 0x36U;
    }

    sha1_init(&ctx);
    sha1_update(&ctx, k_pad, SHA1_BLOCK_SIZE);
    sha1_update(&ctx, data, data_len);
    sha1_final(&ctx, inner_hash);

    memset(k_pad, 0, sizeof(k_pad));
    memcpy(k_pad, key, key_len);
    for (size_t i = 0; i < SHA1_BLOCK_SIZE; i++) {
        k_pad[i] ^= 0x5CU;
    }

    sha1_init(&ctx);
    sha1_update(&ctx, k_pad, SHA1_BLOCK_SIZE);
    sha1_update(&ctx, inner_hash, SHA1_DIGEST_SIZE);
    sha1_final(&ctx, out);

    secure_zero(k_pad, sizeof(k_pad));
    secure_zero(key_hash, sizeof(key_hash));
    secure_zero(inner_hash, sizeof(inner_hash));
}

static int base32_val(char c) {
    if (c >= 'A' && c <= 'Z') {
        return c - 'A';
    }
    if (c >= 'a' && c <= 'z') {
        return c - 'a';
    }
    if (c >= '2' && c <= '7') {
        return (c - '2') + 26;
    }
    return -1;
}

static int base32_decode(const char *src, uint8_t *out, size_t out_cap, size_t *out_len) {
    uint32_t buffer = 0;
    unsigned int bits_left = 0;
    size_t count = 0;
    int seen_pad = 0;

    for (size_t i = 0; src[i] != '\0'; i++) {
        char c = src[i];
        if (c == ' ' || c == '\t' || c == '\r' || c == '\n') {
            continue;
        }
        if (c == '=') {
            seen_pad = 1;
            continue;
        }
        if (seen_pad) {
            return -1;
        }
        int val = base32_val(c);
        if (val < 0) {
            return -1;
        }
        buffer = (buffer << 5) | (uint32_t)val;
        bits_left += 5;
        if (bits_left >= 8) {
            if (count >= out_cap) {
                return -1;
            }
            bits_left -= 8;
            out[count++] = (uint8_t)((buffer >> bits_left) & 0xFFU);
        }
    }

    if (count == 0) {
        return -1;
    }
    *out_len = count;
    return 0;
}

static uint32_t totp_compute(const uint8_t *key, size_t key_len, uint64_t step) {
    uint8_t counter[8];
    uint8_t digest[SHA1_DIGEST_SIZE];
    uint8_t offset;
    uint32_t bin_code;

    write_be64(counter, step);
    hmac_sha1(key, key_len, counter, sizeof(counter), digest);

    offset = digest[SHA1_DIGEST_SIZE - 1] & 0x0FU;
    bin_code = ((uint32_t)(digest[offset] & 0x7FU) << 24) |
               ((uint32_t)digest[offset + 1] << 16) |
               ((uint32_t)digest[offset + 2] << 8) |
               ((uint32_t)digest[offset + 3]);

    secure_zero(digest, sizeof(digest));
    return bin_code % 1000000U;
}

static int ct_eq_6(const char *a, const char *b) {
    unsigned char diff = 0;
    for (size_t i = 0; i < 6; i++) {
        diff |= (unsigned char)a[i] ^ (unsigned char)b[i];
    }
    return diff == 0;
}

static int is_valid_6digits(const char *s) {
    if (s == NULL || strlen(s) != 6) {
        return 0;
    }
    for (size_t i = 0; i < 6; i++) {
        if (s[i] < '0' || s[i] > '9') {
            return 0;
        }
    }
    return 1;
}

static int read_secret_file(const char *path, uint8_t *key, size_t key_cap, size_t *key_len) {
    char raw[MAX_SECRET_TEXT];
    FILE *fp = fopen(path, "rb");
    if (fp == NULL) {
        return -1;
    }

    size_t n = fread(raw, 1, sizeof(raw) - 1, fp);
    int f_err = ferror(fp);
    int f_eof = feof(fp);
    fclose(fp);

    if (f_err || (!f_eof && n == sizeof(raw) - 1)) {
        secure_zero(raw, sizeof(raw));
        return -1;
    }
    raw[n] = '\0';

    int rc = base32_decode(raw, key, key_cap, key_len);
    secure_zero(raw, sizeof(raw));
    return rc;
}

static int parse_int64_strict(const char *s, int64_t *out) {
    char *end = NULL;
    if (s == NULL || *s == '\0') {
        return -1;
    }
    errno = 0;
    long long v = strtoll(s, &end, 10);
    if (errno != 0 || end == s) {
        return -1;
    }
    while (*end == ' ' || *end == '\t' || *end == '\r' || *end == '\n') {
        end++;
    }
    if (*end != '\0') {
        return -1;
    }
    *out = (int64_t)v;
    return 0;
}

static int read_replay_state(const char *path, int *has_last, int64_t *last_step) {
    char buf[64];
    FILE *fp = fopen(path, "r");
    if (fp == NULL) {
        if (errno == ENOENT) {
            *has_last = 0;
            *last_step = -1;
            return 0;
        }
        return -1;
    }

    if (fgets(buf, sizeof(buf), fp) == NULL) {
        fclose(fp);
        return -1;
    }
    fclose(fp);

    if (parse_int64_strict(buf, last_step) != 0 || *last_step < 0) {
        return -1;
    }
    *has_last = 1;
    return 0;
}

static int write_replay_state(const char *path, int64_t step) {
    char tmp_path[4096];
    char content[64];
    int n_path = snprintf(tmp_path, sizeof(tmp_path), "%s.tmp.%ld", path, (long)getpid());
    if (n_path < 0 || (size_t)n_path >= sizeof(tmp_path)) {
        return -1;
    }

    int n_content = snprintf(content, sizeof(content), "%lld\n", (long long)step);
    if (n_content <= 0 || (size_t)n_content >= sizeof(content)) {
        return -1;
    }

    int fd = open(tmp_path, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (fd < 0) {
        return -1;
    }

    size_t written = 0;
    while (written < (size_t)n_content) {
        ssize_t w = write(fd, content + written, (size_t)n_content - written);
        if (w < 0) {
            if (errno == EINTR) {
                continue;
            }
            close(fd);
            unlink(tmp_path);
            return -1;
        }
        written += (size_t)w;
    }

    if (fsync(fd) != 0 && errno != EINVAL) {
        close(fd);
        unlink(tmp_path);
        return -1;
    }
    if (close(fd) != 0) {
        unlink(tmp_path);
        return -1;
    }
    if (rename(tmp_path, path) != 0) {
        unlink(tmp_path);
        return -1;
    }
    return 0;
}

static int cmd_verify(const char *secret_path, const char *code_str, const char *replay_path) {
    uint8_t key[MAX_SECRET_KEY];
    size_t key_len = 0;
    int has_last = 0;
    int64_t last_step = -1;

    if (!is_valid_6digits(code_str)) {
        return 1;
    }

    if (read_secret_file(secret_path, key, sizeof(key), &key_len) != 0) {
        secure_zero(key, sizeof(key));
        return 1;
    }

    time_t now = time(NULL);
    if (now == (time_t)-1 || now < 0) {
        secure_zero(key, sizeof(key));
        return 1;
    }

    if (replay_path != NULL && read_replay_state(replay_path, &has_last, &last_step) != 0) {
        secure_zero(key, sizeof(key));
        return 1;
    }

    int64_t cur_step = (int64_t)now / 30;
    int matched = 0;
    int64_t matched_step = -1;

    for (int64_t d = -1; d <= 1; d++) {
        int64_t cand_step = cur_step + d;
        char cand_str[8];
        if (cand_step < 0) {
            continue;
        }
        uint32_t otp = totp_compute(key, key_len, (uint64_t)cand_step);
        snprintf(cand_str, sizeof(cand_str), "%06u", otp);
        if (ct_eq_6(code_str, cand_str)) {
            matched = 1;
            matched_step = cand_step;
        }
        secure_zero(cand_str, sizeof(cand_str));
    }

    secure_zero(key, sizeof(key));

    if (!matched) {
        return 1;
    }

    if (replay_path != NULL) {
        if (has_last && matched_step <= last_step) {
            return 1;
        }
        if (write_replay_state(replay_path, matched_step) != 0) {
            return 1;
        }
    }

    return 0;
}

static int cmd_generate(const char *secret_path, const char *time_str) {
    uint8_t key[MAX_SECRET_KEY];
    size_t key_len = 0;
    int64_t unix_time = 0;

    if (time_str != NULL) {
        if (parse_int64_strict(time_str, &unix_time) != 0 || unix_time < 0) {
            return 1;
        }
    } else {
        time_t now = time(NULL);
        if (now == (time_t)-1 || now < 0) {
            return 1;
        }
        unix_time = (int64_t)now;
    }

    if (read_secret_file(secret_path, key, sizeof(key), &key_len) != 0) {
        secure_zero(key, sizeof(key));
        return 1;
    }

    uint32_t otp = totp_compute(key, key_len, (uint64_t)unix_time / 30ULL);
    secure_zero(key, sizeof(key));

    printf("%06u\n", otp);
    return 0;
}

static void print_usage(const char *prog) {
    fprintf(stderr,
            "Usage:\n"
            "  %s verify <secret_file> <code> [replay_state_file]\n"
            "  %s generate <secret_file> [unix_time]\n",
            prog, prog);
}

int main(int argc, char **argv) {
    if (argc < 3) {
        print_usage(argc > 0 ? argv[0] : "ota-totp");
        return 2;
    }

    if (strcmp(argv[1], "verify") == 0) {
        if (argc < 4 || argc > 5) {
            print_usage(argv[0]);
            return 2;
        }
        return cmd_verify(argv[2], argv[3], argc == 5 ? argv[4] : NULL);
    }

    if (strcmp(argv[1], "generate") == 0) {
        if (argc < 3 || argc > 4) {
            print_usage(argv[0]);
            return 2;
        }
        return cmd_generate(argv[2], argc == 4 ? argv[3] : NULL);
    }

    print_usage(argv[0]);
    return 2;
}
