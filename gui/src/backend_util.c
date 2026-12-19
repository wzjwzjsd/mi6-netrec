/*
 * backend_util.c — process/parsing helpers for the backend implementations.
 */
#include "backend_util.h"
#include "netrec.h"

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

uint32_t netrec_now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint32_t)(ts.tv_sec * 1000u + ts.tv_nsec / 1000000u);
}

void netrec_strcpy(char *dst, size_t dstsz, const char *src)
{
    if (!dst || dstsz == 0)
        return;
    if (!src)
        src = "";
    /* Self-copy: keep the string, just make sure it is terminated.  This
     * avoids memcpy() on identical (overlapping) buffers (R22 P2). */
    if (dst == src) {
        dst[dstsz - 1] = '\0';
        return;
    }
    size_t n = strlen(src);
    if (n >= dstsz)
        n = dstsz - 1;
    memmove(dst, src, n);
    dst[n] = '\0';
}

int netrec_cmd_capture(const char *const argv[], char *out, size_t outsz,
                       int timeout_ms)
{
    if (!out || outsz == 0)
        return NETREC_CMD_ERR;
    out[0] = '\0';

    int pipefd[2];
    if (pipe(pipefd) != 0)
        return NETREC_CMD_ERR;

    pid_t pid = fork();
    if (pid < 0) {
        close(pipefd[0]);
        close(pipefd[1]);
        return NETREC_CMD_ERR;
    }
    if (pid == 0) {
        /* child */
        int devnull = open("/dev/null", O_WRONLY);
        if (devnull >= 0) {
            dup2(devnull, STDERR_FILENO);
            close(devnull);
        }
        dup2(pipefd[1], STDOUT_FILENO);
        close(pipefd[0]);
        close(pipefd[1]);
        execvp(argv[0], (char *const *)argv);
        _exit(127);
    }

    close(pipefd[1]);
    size_t used = 0;
    uint32_t start = netrec_now_ms();
    int timed_out = 0;
    int overflow = 0;

    for (;;) {
        struct pollfd pfd = { .fd = pipefd[0], .events = POLLIN };
        int wait_ms = 100;
        if (timeout_ms > 0) {
            uint32_t elapsed = netrec_now_ms() - start;
            if (elapsed >= (uint32_t)timeout_ms) {
                timed_out = 1;
                break;
            }
            wait_ms = (int)((uint32_t)timeout_ms - elapsed);
            if (wait_ms > 100)
                wait_ms = 100;
        }
        int pr = poll(&pfd, 1, wait_ms);
        if (pr < 0) {
            if (errno == EINTR)
                continue;
            break;
        }
        if (pr == 0)
            continue;
        char chunk[512];
        ssize_t n = read(pipefd[0], chunk, sizeof(chunk));
        if (n <= 0)
            break;
        if (used + (size_t)n + 1 > outsz) {
            /* output does not fit: keep the prefix, flag overflow, kill */
            size_t copy = outsz - used - 1;
            if (copy > 0) {
                memcpy(out + used, chunk, copy);
                used += copy;
            }
            overflow = 1;
            break;
        }
        memcpy(out + used, chunk, (size_t)n);
        used += (size_t)n;
    }
    close(pipefd[0]);

    if (timed_out || overflow)
        kill(pid, SIGKILL);

    /* Reap the child; a child that closed stdout early may still be running,
     * so keep the timeout in force until it exits (R22 P1-12). */
    int status = 0;
    pid_t wr;
    for (;;) {
        wr = waitpid(pid, &status, WNOHANG);
        if (wr == pid || wr < 0)
            break;
        if (timeout_ms > 0 && !timed_out &&
            netrec_now_ms() - start >= (uint32_t)timeout_ms) {
            timed_out = 1;
            kill(pid, SIGKILL);
        }
        struct timespec ts = { .tv_sec = 0, .tv_nsec = 5 * 1000 * 1000 };
        nanosleep(&ts, NULL);
    }
    out[used] = '\0';

    if (timed_out)
        return NETREC_CMD_TIMEOUT;
    if (overflow)
        return NETREC_CMD_OVERFLOW;
    if (wr < 0)
        return NETREC_CMD_ERR;
    if (WIFEXITED(status))
        return WEXITSTATUS(status);
    if (WIFSIGNALED(status))
        return 128 + WTERMSIG(status);
    return NETREC_CMD_ERR;
}

int netrec_cmd_spawn(const char *const argv[])
{
    pid_t pid = fork();
    if (pid < 0)
        return -1;
    if (pid == 0) {
        setsid();
        pid_t pid2 = fork();
        if (pid2 < 0)
            _exit(127);
        if (pid2 > 0)
            _exit(0); /* intermediate exits, grandchild is reparented */
        int devnull = open("/dev/null", O_RDWR);
        if (devnull >= 0) {
            dup2(devnull, STDIN_FILENO);
            dup2(devnull, STDOUT_FILENO);
            dup2(devnull, STDERR_FILENO);
            close(devnull);
        }
        execvp(argv[0], (char *const *)argv);
        _exit(127);
    }
    int status = 0;
    waitpid(pid, &status, 0);
    return 0;
}

int netrec_cmd_start(const char *const argv[], const char *out_path,
                     const char *run_dir, int *pid_out)
{
    if (!argv || !argv[0] || !pid_out)
        return -1;
    *pid_out = -1;

    pid_t pid = fork();
    if (pid < 0)
        return -1;
    if (pid == 0) {
        /* child: own session, stdout -> out_path, stderr dropped */
        setsid();
        int devnull = open("/dev/null", O_RDWR);
        if (devnull >= 0) {
            dup2(devnull, STDIN_FILENO);
            dup2(devnull, STDERR_FILENO);
        }
        int out = out_path ? open(out_path, O_WRONLY | O_CREAT | O_TRUNC, 0644)
                           : -1;
        if (out >= 0) {
            dup2(out, STDOUT_FILENO);
            close(out);
        } else if (devnull >= 0) {
            dup2(devnull, STDOUT_FILENO);
        }
        if (devnull >= 0)
            close(devnull);
        if (run_dir && run_dir[0])
            setenv("NETREC_RUN", run_dir, 1);
        execvp(argv[0], (char *const *)argv);
        _exit(127);
    }
    *pid_out = (int)pid;
    return 0;
}

int netrec_cmd_poll(int pid, int *exit_code)
{
    if (pid <= 0)
        return -1;
    int status = 0;
    pid_t r = waitpid((pid_t)pid, &status, WNOHANG);
    if (r == 0)
        return 0;
    if (r < 0)
        return -1;
    if (exit_code) {
        if (WIFEXITED(status))
            *exit_code = WEXITSTATUS(status);
        else if (WIFSIGNALED(status))
            *exit_code = 128 + WTERMSIG(status);
        else
            *exit_code = -1;
    }
    return 1;
}

void netrec_cmd_kill(int pid)
{
    if (pid <= 0)
        return;
    kill((pid_t)pid, SIGKILL);
    int status = 0;
    waitpid((pid_t)pid, &status, 0);
}

int netrec_parse_kv(const char *text,
                    int (*cb)(const char *key, const char *val, void *ud),
                    void *ud)
{
    char *copy = strdup(text ? text : "");
    if (!copy)
        return 0;
    int count = 0;
    char *saveptr = NULL;
    for (char *line = strtok_r(copy, "\n", &saveptr); line;
         line = strtok_r(NULL, "\n", &saveptr)) {
        while (*line == ' ' || *line == '\t')
            line++;
        size_t len = strlen(line);
        while (len > 0 && (line[len - 1] == '\r' || line[len - 1] == ' '))
            line[--len] = '\0';
        if (len == 0 || line[0] == '#')
            continue;
        char *eq = strchr(line, '=');
        if (!eq)
            continue;
        *eq = '\0';
        count++;
        if (cb && cb(line, eq + 1, ud) != 0)
            break;
    }
    free(copy);
    return count;
}

long netrec_read_file(const char *path, char *buf, size_t bufsz)
{
    if (!buf || bufsz == 0)
        return -1;
    buf[0] = '\0';
    FILE *fp = fopen(path, "r");
    if (!fp)
        return -1;
    size_t n = fread(buf, 1, bufsz - 1, fp);
    buf[n] = '\0';
    fclose(fp);
    return (long)n;
}

void netrec_tail_lines(char *text, int max_lines)
{
    if (!text || max_lines <= 0)
        return;
    int lines = 0;
    size_t len = strlen(text);
    for (size_t i = len; i > 0; i--) {
        if (text[i - 1] == '\n') {
            if (lines == max_lines) {
                memmove(text, text + i, len - i + 1);
                return;
            }
            lines++;
        }
    }
}

void netrec_fmt_size(uint64_t bytes, char *out, size_t outsz)
{
    if (bytes >= (uint64_t)1024 * 1024 * 1024)
        snprintf(out, outsz, "%.1f GB", (double)bytes / (1024.0 * 1024.0 * 1024.0));
    else if (bytes >= 1024 * 1024)
        snprintf(out, outsz, "%.1f MB", (double)bytes / (1024.0 * 1024.0));
    else if (bytes >= 1024)
        snprintf(out, outsz, "%.1f KB", (double)bytes / 1024.0);
    else
        snprintf(out, outsz, "%llu B", (unsigned long long)bytes);
}

void netrec_fmt_speed(double bps, char *out, size_t outsz)
{
    if (bps >= 1024.0 * 1024.0)
        snprintf(out, outsz, "%.1f MB/s", bps / (1024.0 * 1024.0));
    else if (bps >= 1024.0)
        snprintf(out, outsz, "%.0f KB/s", bps / 1024.0);
    else
        snprintf(out, outsz, "%.0f B/s", bps);
}

/* ---- shared state helpers ------------------------------------------------ */

void netrec_state_init(netrec_state_t *st)
{
    memset(st, 0, sizeof(*st));
    netrec_strcpy(st->mode, sizeof(st->mode), "mock");
    netrec_strcpy(st->device, sizeof(st->device), "Android 设备");
    netrec_strcpy(st->kernel, sizeof(st->kernel), "Linux 4.4.78 · aarch64");
    netrec_strcpy(st->version, sizeof(st->version), "3.0");
    netrec_strcpy(st->build, sizeof(st->build), "2026-12-17");
    netrec_strcpy(st->git, sizeof(st->git), "gui-v3");
    netrec_strcpy(st->gui_version, sizeof(st->gui_version), "Nura Recovery GUI 3.0");
    netrec_strcpy(st->backend_name, sizeof(st->backend_name), "mock");
    netrec_strcpy(st->target_part, sizeof(st->target_part), "recovery");
    st->part_boot_size = 64ULL * 1024 * 1024;
    st->part_recovery_size = 64ULL * 1024 * 1024;
    st->part_system_size = 3ULL * 1024 * 1024 * 1024;
    netrec_strcpy(st->images_dir, sizeof(st->images_dir), "/cache/images");
    netrec_strcpy(st->backup_dir, sizeof(st->backup_dir), "/cache/backups");
    netrec_strcpy(st->iface, sizeof(st->iface), "wlan0");
    st->wifi = NETREC_WIFI_UNKNOWN;
    st->wifi_signal = -1;
    st->ssh_port = 22;
    st->ssh_port_alt = 2222;
    netrec_strcpy(st->ssh_ports, sizeof(st->ssh_ports), "22 2222");
    st->web_port = 8080;
    netrec_strcpy(st->pref_theme, sizeof(st->pref_theme), "dark");
    netrec_strcpy(st->pref_lang, sizeof(st->pref_lang), "zh");
    netrec_strcpy(st->lock, sizeof(st->lock), "idle");
    st->flash = NETREC_FLASH_IDLE;
    st->flash_dryrun = 1;
    st->flash_verified = -1;
    st->image_selected = -1;
    netrec_strcpy(st->image_target, sizeof(st->image_target), "recovery");
    st->flash_percent = 0;
    st->flash_eta_s = -1;
    st->backup_state = NETREC_OP_IDLE;
    st->restore_state = NETREC_OP_IDLE;
    st->restore_eta_s = -1;
    netrec_strcpy(st->log_current, sizeof(st->log_current), "netrec");
    netrec_strcpy(st->service_summary, sizeof(st->service_summary),
                  "sshd 运行中 · web 运行中 · 无异常");
    st->flash_view = NETREC_FLASH_VIEW_LIST;
    st->backup_view = NETREC_BACKUP_VIEW_MAIN;
}

const char *netrec_err_text(const char *token, const char *fallback)
{
    if (!token || !token[0])
        return (fallback && fallback[0]) ? fallback : "操作失败，请稍后重试。";
    if (strcmp(token, "confirm-required") == 0)
        return "需要二次确认后才能继续，请重新确认。";
    if (strcmp(token, "danger-ack-required") == 0)
        return "写入 system 分区需要额外确认，请勾选风险并长按确认。";
    if (strcmp(token, "bad-target") == 0)
        return "目标分区无效，请返回重新选择 boot、recovery 或 system。";
    if (strcmp(token, "bad-mode") == 0)
        return "写入模式无效，请返回重新选择试运行或正式刷写。";
    if (strcmp(token, "not-found") == 0)
        return "找不到文件，可能已被移动或删除，请刷新列表后重试。";
    if (strcmp(token, "bad-name") == 0)
        return "文件名称不符合要求，请使用字母、数字、点、短横线或下划线。";
    if (strcmp(token, "empty") == 0)
        return "文件为空，请重新上传或选择其他文件。";
    if (strcmp(token, "no-partition") == 0)
        return "找不到目标分区，请检查设备分区或换一个目标分区。";
    if (strcmp(token, "too-large") == 0)
        return "文件大小超过目标分区容量，请选择更小的文件或正确分区。";
    if (strcmp(token, "bad-bootimg") == 0)
        return "镜像格式不正确，不是可写入 boot 或 recovery 的镜像，请更换镜像。";
    if (strcmp(token, "md5-failed") == 0)
        return "无法计算文件校验值，请检查存储后重试。";
    if (strcmp(token, "verify-failed") == 0)
        return "写入后核对不一致，请勿重启，尝试重新写入或查看日志。";
    if (strcmp(token, "md5-mismatch") == 0)
        return "备份文件校验值与记录不一致，文件可能已损坏，请重新备份。";
    if (strcmp(token, "io-error") == 0)
        return "读写设备失败，请检查存储空间或设备状态后重试。";
    if (strcmp(token, "snapshot-failed") == 0)
        return "写入前保存当前分区失败，请检查存储空间后重试。";
    if (strcmp(token, "lock-busy") == 0)
        return "设备正在执行其他操作，请稍候再试。";
    if (strcmp(token, "stream-only") == 0)
        return "system 分区较大，只能直接保存到电脑。";
    if (strcmp(token, "no-space") == 0)
        return "设备空间不足，请删除不需要的文件或改为直接保存到电脑。";
    if (strcmp(token, "exists") == 0)
        return "同名备份已存在，请确认是否覆盖。";
    if (strcmp(token, "token-expired") == 0)
        return "等待超时，请重新开始备份。";
    if (strcmp(token, "bad-dest") == 0)
        return "备份方式无效，请重新选择保存位置。";
    if (strcmp(token, "psk-required") == 0)
        return "请输入 Wi-Fi 密码后重试。";
    if (strcmp(token, "bad-psk") == 0 || strcmp(token, "pre-shared key mismatch") == 0)
        return "Wi-Fi 密码不正确，请重新输入。";
    if (strcmp(token, "bad-ssid") == 0 || strcmp(token, "ssid-required") == 0)
        return "Wi-Fi 名称无效，请重新选择网络。";
    if (strcmp(token, "no-wlan0") == 0)
        return "未找到无线网卡，请检查设备后重试。";
    if (strcmp(token, "profile-write-failed") == 0)
        return "保存 Wi-Fi 设置失败，请检查存储空间后重试。";
    if (strcmp(token, "misc-write-failed") == 0 || strcmp(token, "reboot-failed") == 0)
        return "写入启动标记失败，无法自动重启，请检查设备。";
    if (strcmp(token, "wifi-backend-missing") == 0)
        return "当前环境不支持 Wi-Fi 设置。";
    if (strcmp(token, "bad-value") == 0 || strcmp(token, "bad-request") == 0)
        return "设置值无效，请重试。";
    if (strcmp(token, "stream-only") == 0)
        return "system 分区较大，只能直接保存到电脑。";
    return (fallback && fallback[0]) ? fallback : "操作失败，请稍后重试。";
}

const char *netrec_wifi_name(netrec_wifi_t w)
{
    switch (w) {
    case NETREC_WIFI_UP:         return "UP";
    case NETREC_WIFI_DOWN:       return "DOWN";
    case NETREC_WIFI_CONNECTING: return "CONNECTING";
    case NETREC_WIFI_FAIL:       return "FAIL";
    default:                     return "UNKNOWN";
    }
}

const char *netrec_flash_name(netrec_flash_t f)
{
    switch (f) {
    case NETREC_FLASH_ARMED:   return "ARMED";
    case NETREC_FLASH_RUNNING: return "RUNNING";
    case NETREC_FLASH_DONE:    return "DONE";
    case NETREC_FLASH_ERROR:   return "ERROR";
    case NETREC_FLASH_CANCELLED: return "CANCELLED";
    default:                   return "IDLE";
    }
}

const char *netrec_mode_name(const char *mode)
{
    if (!mode)
        return "unknown";
    if (strcmp(mode, "recovery") == 0)
        return "recovery";
    if (strcmp(mode, "distro") == 0)
        return "distro";
    if (strcmp(mode, "mock") == 0)
        return "mock";
    return mode;
}
