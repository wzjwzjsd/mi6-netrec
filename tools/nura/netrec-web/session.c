#include "session.h"

#include <fcntl.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define MAX_SESSIONS 64
#define MAX_RATE_KEYS 128

typedef struct {
    int used;
    char id[72];
    time_t created;
    time_t last_seen;
} session_entry_t;

typedef struct {
    int used;
    char key[80];
    int fails;
    time_t lock_until;
} rate_entry_t;

static pthread_mutex_t g_mu = PTHREAD_MUTEX_INITIALIZER;
static session_entry_t g_sessions[MAX_SESSIONS];
static rate_entry_t g_rates[MAX_RATE_KEYS];

static time_t mono_or_wall(void) {
    return time(NULL);
}

void random_hex(char *out, size_t bytes) {
    static const char hex[] = "0123456789abcdef";
    unsigned char buf[128];
    size_t need = bytes > sizeof(buf) ? sizeof(buf) : bytes;
    int got = 0;
    int fd = open("/dev/urandom", O_RDONLY | O_CLOEXEC);
    if (fd >= 0) {
        size_t off = 0;
        while (off < need) {
            ssize_t n = read(fd, buf + off, need - off);
            if (n <= 0) break;
            off += (size_t)n;
        }
        close(fd);
        if (off == need) got = 1;
    }
    if (!got) {
        struct timespec ts;
        clock_gettime(CLOCK_REALTIME, &ts);
        uint64_t x = (uint64_t)ts.tv_nsec ^ ((uint64_t)ts.tv_sec << 20) ^
                     ((uint64_t)getpid() << 7) ^ (uintptr_t)&ts;
        for (size_t i = 0; i < need; i++) {
            x ^= x << 13;
            x ^= x >> 7;
            x ^= x << 17;
            buf[i] = (unsigned char)(x & 0xff);
        }
    }
    for (size_t i = 0; i < need; i++) {
        out[i * 2] = hex[buf[i] >> 4];
        out[i * 2 + 1] = hex[buf[i] & 0x0f];
    }
    out[need * 2] = '\0';
}

void session_init(void) {
    pthread_mutex_lock(&g_mu);
    memset(g_sessions, 0, sizeof(g_sessions));
    memset(g_rates, 0, sizeof(g_rates));
    pthread_mutex_unlock(&g_mu);
}

static void purge_sessions_locked(time_t now) {
    for (int i = 0; i < MAX_SESSIONS; i++) {
        if (g_sessions[i].used && now - g_sessions[i].last_seen > SESSION_IDLE_SECONDS) {
            g_sessions[i].used = 0;
        }
    }
}

int session_create(char *id_out, size_t cap) {
    char id[72];
    random_hex(id, 32);
    if (cap < strlen(id) + 1) return 0;
    time_t now = mono_or_wall();
    pthread_mutex_lock(&g_mu);
    purge_sessions_locked(now);
    int slot = -1;
    for (int i = 0; i < MAX_SESSIONS; i++) {
        if (!g_sessions[i].used) {
            slot = i;
            break;
        }
    }
    if (slot < 0) {
        int oldest = 0;
        for (int i = 1; i < MAX_SESSIONS; i++) {
            if (g_sessions[i].last_seen < g_sessions[oldest].last_seen) oldest = i;
        }
        slot = oldest;
    }
    memset(&g_sessions[slot], 0, sizeof(g_sessions[slot]));
    g_sessions[slot].used = 1;
    strcpy(g_sessions[slot].id, id);
    g_sessions[slot].created = now;
    g_sessions[slot].last_seen = now;
    pthread_mutex_unlock(&g_mu);
    strcpy(id_out, id);
    return 1;
}

int session_validate(const char *id) {
    if (!id || !*id || strlen(id) > 70) return 0;
    time_t now = mono_or_wall();
    int ok = 0;
    pthread_mutex_lock(&g_mu);
    purge_sessions_locked(now);
    for (int i = 0; i < MAX_SESSIONS; i++) {
        if (g_sessions[i].used && strcmp(g_sessions[i].id, id) == 0) {
            g_sessions[i].last_seen = now;
            ok = 1;
            break;
        }
    }
    pthread_mutex_unlock(&g_mu);
    return ok;
}

void session_destroy(const char *id) {
    if (!id || !*id) return;
    pthread_mutex_lock(&g_mu);
    for (int i = 0; i < MAX_SESSIONS; i++) {
        if (g_sessions[i].used && strcmp(g_sessions[i].id, id) == 0) {
            g_sessions[i].used = 0;
        }
    }
    pthread_mutex_unlock(&g_mu);
}

int session_remaining(const char *id) {
    if (!id || !*id) return 0;
    time_t now = mono_or_wall();
    int rem = 0;
    pthread_mutex_lock(&g_mu);
    for (int i = 0; i < MAX_SESSIONS; i++) {
        if (g_sessions[i].used && strcmp(g_sessions[i].id, id) == 0) {
            long idle = (long)(now - g_sessions[i].last_seen);
            if (idle < 0) idle = 0;
            if (idle <= SESSION_IDLE_SECONDS) rem = (int)(SESSION_IDLE_SECONDS - idle);
            break;
        }
    }
    pthread_mutex_unlock(&g_mu);
    return rem;
}

static rate_entry_t *rate_find_locked(const char *key, int create) {
    int free_slot = -1;
    for (int i = 0; i < MAX_RATE_KEYS; i++) {
        if (g_rates[i].used) {
            if (strcmp(g_rates[i].key, key) == 0) return &g_rates[i];
        } else if (free_slot < 0) {
            free_slot = i;
        }
    }
    if (!create || free_slot < 0) return NULL;
    memset(&g_rates[free_slot], 0, sizeof(g_rates[free_slot]));
    g_rates[free_slot].used = 1;
    strncpy(g_rates[free_slot].key, key, sizeof(g_rates[free_slot].key) - 1);
    return &g_rates[free_slot];
}

int rate_check(const char *key, int *retry_after) {
    time_t now = mono_or_wall();
    int locked = 0;
    pthread_mutex_lock(&g_mu);
    rate_entry_t *e = rate_find_locked(key, 0);
    if (e && e->lock_until > now) {
        locked = 1;
        if (retry_after) *retry_after = (int)(e->lock_until - now);
    } else if (e && e->lock_until != 0) {
        e->lock_until = 0;
        e->fails = 0;
    }
    pthread_mutex_unlock(&g_mu);
    return locked;
}

void rate_fail(const char *key, int *remaining, int *locked, int *retry_after) {
    time_t now = mono_or_wall();
    if (remaining) *remaining = 0;
    if (locked) *locked = 0;
    if (retry_after) *retry_after = 0;
    pthread_mutex_lock(&g_mu);
    rate_entry_t *e = rate_find_locked(key, 1);
    if (!e) {
        pthread_mutex_unlock(&g_mu);
        return;
    }
    if (e->lock_until != 0 && e->lock_until <= now) {
        e->lock_until = 0;
        e->fails = 0;
    }
    e->fails++;
    if (e->fails >= SESSION_MAX_FAILS) {
        e->lock_until = now + SESSION_COOLDOWN_SECONDS;
        e->fails = 0;
        if (locked) *locked = 1;
        if (retry_after) *retry_after = SESSION_COOLDOWN_SECONDS;
    } else {
        if (remaining) *remaining = SESSION_MAX_FAILS - e->fails;
    }
    pthread_mutex_unlock(&g_mu);
}

void rate_reset(const char *key) {
    pthread_mutex_lock(&g_mu);
    rate_entry_t *e = rate_find_locked(key, 0);
    if (e) {
        e->fails = 0;
        e->lock_until = 0;
    }
    pthread_mutex_unlock(&g_mu);
}
