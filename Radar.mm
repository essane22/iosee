//
//  Radar.mm —— v6：锁定 GWorld，严格找 Level
//
//  v5 诊断结论：
//    GWorld = 0x2004fb820（跨重启稳定，是 __DATA 段里的全局指针）
//    但 Level 偏移 0x80 / 0xB8 都不对（lvtable 落在堆区、actors 只有 2 个有效）
//
//  v6 做法：
//    1. 用 v5 已验证的方式定位 GWorld（扫 __DATA 找那个 world）
//    2. 扫 GWorld + 0x000 ~ +0x1000，逐个指针验证是否像 ULevel
//    3. 验证标准：vtable 必须落在 __DATA_CONST/__TEXT（0x10xxxxxxx），
//                 actors 数组前 10 个指针互不相同
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <mach/mach.h>
#import <mach/vm_map.h>
#import <mach/vm_region.h>
#import <dispatch/dispatch.h>
#import <os/log.h>
#import <math.h>
#import <unistd.h>
#import <string.h>

#define LOG(fmt, ...) do { \
    NSString *__msg = [NSString stringWithFormat:(fmt), ##__VA_ARGS__]; \
    os_log_with_type(OS_LOG_DEFAULT, OS_LOG_TYPE_DEFAULT, \
                     "[Radar] %{public}s", __msg.UTF8String); \
} while (0)

static inline bool in_range(uintptr_t a) {
    return a >= 0x100000000ULL && a < 0x400000000ULL;
}

// vtable 必须落在主二进制的 __DATA_CONST / __TEXT（0x10xxxxxxx 区间）
static inline bool looks_like_vtable(uintptr_t v) {
    return v >= 0x100000000ULL && v < 0x120000000ULL;
}

static bool safe_read(uintptr_t addr, void *buf, size_t size) {
    if (!in_range(addr)) return false;
    vm_size_t out = 0;
    kern_return_t kr = vm_read_overwrite(mach_task_self(), (vm_address_t)addr,
                                         (vm_size_t)size, (vm_address_t)(uintptr_t)buf, &out);
    return kr == KERN_SUCCESS && out == size;
}
static bool safe_ptr(uintptr_t a, uintptr_t *o) { return safe_read(a, o, 8); }
static bool safe_i32(uintptr_t a, int32_t *o)  { return safe_read(a, o, 4); }

static bool segment_range(const char *want, uintptr_t *s, uintptr_t *sz) {
    const struct mach_header_64 *hdr = NULL; intptr_t slide = 0;
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const struct mach_header *h = _dyld_get_image_header(i);
        if (h && h->filetype == MH_EXECUTE) {
            hdr = (const struct mach_header_64 *)h;
            slide = _dyld_get_image_vmaddr_slide(i);
            break;
        }
    }
    if (!hdr) return false;
    const uint8_t *p = (const uint8_t *)(hdr + 1);
    for (uint32_t i = 0; i < hdr->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)p;
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            char nm[17]; memset(nm, 0, sizeof(nm)); memcpy(nm, seg->segname, 16);
            if (strncmp(nm, want, strlen(want)) == 0 && seg->vmsize > 0x1000) {
                *s = (uintptr_t)seg->vmaddr + (uintptr_t)slide;
                *sz = (uintptr_t)seg->vmsize;
                return true;
            }
        }
        p += lc->cmdsize;
    }
    return false;
}

static uintptr_t g_world = 0;

// 在 __DATA 段里找 GWorld：它的 +0 是 vtable，且是个大对象
static bool locate_gworld(void) {
    uintptr_t start = 0, size = 0;
    if (!segment_range("__DATA", &start, &size)) { LOG(@"没找到 __DATA"); return false; }

    int best_off = -1;
    uintptr_t best = 0;

    uintptr_t scanned = 0;
    for (uintptr_t addr = start; addr + 8 < start + size && scanned < 400000; addr += 8) {
        scanned++;
        uintptr_t p = 0;
        if (!safe_ptr(addr, &p)) continue;
        if (!in_range(p)) continue;
        uintptr_t vt = 0;
        if (!safe_ptr(p, &vt)) continue;
        if (!looks_like_vtable(vt)) continue;      // 必须是 UObject
        // UWorld 的特征：对象前 0x200 字节里有多个合法指针
        int ok = 0;
        for (int off = 0x8; off < 0x200; off += 8) {
            uintptr_t v = 0;
            if (!safe_ptr(p + (uintptr_t)off, &v)) continue;
            if (in_range(v)) ok++;
        }
        if (ok >= 3) {
            LOG(@"GWorld 候选: 槽位=0x%lx world=0x%lx vtable=0x%lx 内部指针数=%d",
                (unsigned long)addr, (unsigned long)p, (unsigned long)vt, ok);
            g_world = p;
            return true;
        }
    }
    LOG(@"没找到 GWorld（扫描 %lu）", (unsigned long)scanned);
    return false;
}

// 验证一个指针像不像 ULevel
static bool looks_like_level(uintptr_t level, uintptr_t *out_actors, int32_t *out_num) {
    if (!in_range(level)) return false;
    uintptr_t vt = 0;
    if (!safe_ptr(level, &vt)) return false;
    if (!looks_like_vtable(vt)) return false;       // ← v5 失败的关键：没查 vtable 区间

    // Level 内部找 actors 数组（TArray: data ptr + count + capacity）
    for (int off = 0x80; off <= 0x200; off += 8) {
        uintptr_t arr = 0;
        if (!safe_ptr(level + (uintptr_t)off, &arr)) continue;
        if (!in_range(arr)) continue;
        int32_t num = 0, cap = 0;
        if (!safe_i32(level + (uintptr_t)off + 8, &num)) continue;
        if (!safe_i32(level + (uintptr_t)off + 12, &cap)) continue;
        if (num < 20 || num > 30000) continue;
        if (cap < num || cap > num * 4) continue;

        // 前 10 个指针必须互不相同
        uintptr_t seen[10] = {0}; int nseen = 0;
        for (int i = 0; i < 10 && i < num; i++) {
            uintptr_t a = 0;
            if (!safe_ptr(arr + (uintptr_t)i * 8, &a)) { nseen = 0; break; }
            if (!in_range(a)) { nseen = 0; break; }
            bool dup = false;
            for (int k = 0; k < nseen; k++) if (seen[k] == a) { dup = true; break; }
            if (dup) { nseen = 0; break; }
            seen[nseen++] = a;
        }
        if (nseen == 10) {
            *out_actors = arr; *out_num = num;
            LOG(@"  ✓ Level: 0x%lx (偏移0x%x) vtable=0x%lx actors=0x%lx num=%d cap=%d",
                (unsigned long)level, off, (unsigned long)vt,
                (unsigned long)arr, num, cap);
            return true;
        }
    }
    return false;
}

static void probe_level(void) {
    if (!g_world) return;
    LOG(@"扫 GWorld(0x%lx) 里的 Level 指针 ...", (unsigned long)g_world);
    int found = 0;
    for (int off = 0x0; off <= 0x1000; off += 8) {
        uintptr_t v = 0;
        if (!safe_ptr(g_world + (uintptr_t)off, &v)) continue;
        uintptr_t actors = 0; int32_t num = 0;
        if (looks_like_level(v, &actors, &num)) {
            LOG(@"★ Level 偏移 = 0x%x", off);
            found++;
            if (found >= 2) break;
        }
    }
    if (!found) LOG(@"GWorld 里没找到合格 Level（vtable 区间检查生效）");
}

__attribute__((constructor))
static void radar_init(void) {
    LOG(@"Radar.dylib v6 已注入 pid=%d", getpid());
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        sleep(15);
        @autoreleasepool {
            if (locate_gworld()) probe_level();
        }
        sleep(20);
        @autoreleasepool {
            if (g_world) probe_level();
        }
        LOG(@"v6 完成");
    });
}
