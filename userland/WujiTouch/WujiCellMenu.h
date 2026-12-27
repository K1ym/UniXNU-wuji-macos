// SPDX-License-Identifier: BSD-2-Clause-Patent
// The mobile network in the menu: what the kernel (kern.wuji_cell) and wuji-cell.sh ($db/now, its words are explained there) say, in the user's
// words, and the choice, which is the name of the one file in a directory. Plain C, so that all of it is tested without a Mac; WujiCellMenu.swift
// only shows it.
#pragma once
#include <errno.h>
#include <fcntl.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <unistd.h>

#ifndef WUJI_CELL_ROOT   // tests only
#define WUJI_CELL_ROOT ""
#endif

enum { WujiCellOff, WujiCellAny, WujiCellCard1, WujiCellCard2, WujiCellChoices };

/// One look, taken when the menu opens. chosen: -1 when there is none, or more than one.
typedef struct {
    int chosen;
    char now[32], line[256];
} WujiCellSeen;

static inline const char *WujiCellName(int choice) {
    static const char *const names[] = {"off", "any", "card1", "card2"};
    return names[choice];
}

static inline const char *WujiCellLabel(int choice) {
    static const char *const labels[] = {"关闭", "自动", "实体卡", "eSIM"};
    return labels[choice];
}

static inline void WujiCellPath(char *path, size_t size, int choice) {
    snprintf(path, size, "%s/Library/Preferences/org.unixnu.cell/%s", WUJI_CELL_ROOT, WujiCellName(choice));
}

/// False on a kernel without the mobile network: then there is nothing to show.
static inline bool WujiCellLook(WujiCellSeen *seen) {
    char path[1024];
    size_t size = sizeof(seen->line) - 1;
    memset(seen, 0, sizeof(*seen));
    seen->chosen = -1;
    if (sysctlbyname("kern.wuji_cell", seen->line, &size, NULL, 0)) return false;

    const int fd = open(WUJI_CELL_ROOT "/private/var/db/wuji-cell/now", O_RDONLY | O_CLOEXEC);
    if (fd >= 0) {
        if (read(fd, seen->now, sizeof(seen->now) - 1) > 0) seen->now[strcspn(seen->now, "\n")] = 0;
        close(fd);
    }
    int there = 0;
    for (int i = 0; i < WujiCellChoices; i++) {
        WujiCellPath(path, sizeof(path), i);
        struct stat st;
        if (lstat(path, &st) == 0) {
            seen->chosen = i;
            there++;
        }
    }
    if (there != 1) seen->chosen = -1;
    return true;
}

/// Is KEY=VALUE in the line, KEY being there only once?
static inline bool WujiCellSays(const char *line, const char *key, const char *value) {
    const size_t k = strlen(key), n = strlen(value);
    int keys = 0;
    bool same = false;
    for (const char *w = line + strspn(line, " \n"); *w; w += strcspn(w, " \n"), w += strspn(w, " \n")) {
        if (strncmp(w, key, k) || w[k] != '=') continue;
        keys++;
        same = strcspn(w + k + 1, " \n") == n && !strncmp(w + k + 1, value, n);
    }
    return keys == 1 && same;
}

static inline const char *WujiCellText(const WujiCellSeen *seen) {
    static const char *const whys[][2] = {
        {"none", "正在连接"}, {"nocard", "没有 SIM 卡"}, {"slot", "正在切换 SIM 卡，一直这样就重启"}, {"locked", "要解锁 SIM 卡"},
        {"nosignal", "没有信号"}, {"denied", "运营商拒绝"}, {"roaming", "漫游中未连接"}, {"nodial", "暂时连不上"},
        {"apn", "运营商拒绝（接入点不对）"},
    };
    const char *const line = seen->line;
    const bool down = WujiCellSays(line, "stage", "off"), broken = WujiCellSays(line, "stage", "failed");

    if (seen->chosen == WujiCellOff) {   // wuji-cell.sh sees it within 3 seconds, and then it takes up to 10
        return !strcmp(seen->now, "off") ? "已关闭" : !strcmp(seen->now, "stuck") ? "关闭失败，请重启" : "正在关闭";
    }
    if (!strcmp(seen->now, "blocked")) return "已停用（上次没能正常启动，先选“关闭”再选卡可重试）";
    if (!strcmp(seen->now, "failed") || broken) return "出错（重启后可用）";
    if (!strcmp(seen->now, "waiting")) return "正在连接";
    if (down) return seen->chosen < 0 ? "已关闭" : "重启后连接";
    const char *text = "状态未知";
    if (WujiCellSays(line, "stage", "online")) text = "已连接";
    else if (WujiCellSays(line, "stage", "starting")) text = "正在连接";
    else if (WujiCellSays(line, "stage", "stopping")) text = "正在关闭";
    else if (WujiCellSays(line, "stage", "waiting")) {
        for (size_t i = 0; i < sizeof(whys) / sizeof(*whys); i++) {
            if (WujiCellSays(line, "why", whys[i][0])) text = whys[i][1];
        }
    }
    return text;
}

/// "Off" is a request until wuji-cell.sh says that it is done: another choice before that would take it back unseen. Blocked: "off" first.
static inline bool WujiCellMay(const WujiCellSeen *seen, int choice) {
    if (choice == WujiCellOff) return true;
    return seen->chosen == WujiCellOff ? !strcmp(seen->now, "off") : strcmp(seen->now, "blocked") != 0;
}

/// It runs with another choice than the one that is made now.
static inline bool WujiCellPending(const WujiCellSeen *seen) {
    return seen->chosen > WujiCellOff && !strncmp(seen->now, "on ", 3) && strcmp(seen->now + 3, WujiCellName(seen->chosen));
}

/// 0, or an errno. EBUSY: not now, whatever the menu showed when it was opened. Whatever is there gets the new name, so that one is left, and
/// never none in between.
static inline int WujiCellChoose(int choice) {
    char from[1024], to[1024];
    bool made = false;
    WujiCellSeen seen;
    if (!WujiCellLook(&seen) || !WujiCellMay(&seen, choice)) return EBUSY;
    if (seen.chosen == choice) return 0;
    WujiCellPath(to, sizeof(to), choice);
    for (int i = 0; i < WujiCellChoices; i++) {
        if (i == choice) continue;
        WujiCellPath(from, sizeof(from), i);
        if (rename(from, to) == 0) made = true;
        else if (errno != ENOENT) return errno;
    }
    if (made) return 0;
    const int fd = open(to, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0644);
    if (fd < 0) return errno;
    close(fd);
    return 0;
}
