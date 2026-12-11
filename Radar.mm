//
//  Radar.mm —— v5 诊断版
//
//  不猜、不标定、不写死偏移。只做一件事：
//  把 __DATA 段里所有"像 UWorld"的候选全列出来，附带每个候选的
//  vtable、level、actor 数量、前几个 actor 指针，让我们用数据判断
//  哪个是真的、结构长什么样。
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

static bool safe_read(uintptr_t addr, void *buf, size_t size) {
    if (!in_range(addr)) return false;
    vm_size_t out = 0;
    kern_return_t kr = vm_read_overwrite(mach_task_self(), (vm_address_t)addr,
                                         (vm_size_t)size, (vm_address_t)(uintptr_t)buf, &out);
    return kr == KERN_SUCCESS && out == size;
}
static bool safe_ptr(uintptr_t a, uintptr_t *o) { return safe_read(a, o, 8); }
static bool safe_u32(uintptr_t a, uint32_t *o) { return safe_read(a, o, 4); }
static bool safe_i32(uintptr_t a, int32_t *o)  { return safe_read(a, o, 4); }

static bool data_segment(uintptr_t *out_start, uintptr_t *out_size) {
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
            if (strncmp(nm, "__DATA", 6) == 0 && seg->vmsize > 0x1000) {
                *out_start = (uintptr_t)seg->vmaddr + (uintptr_t)slide;
                *out_size = (uintptr_t)seg->vmsize;
                return true;
            }
        }
        p += lc->cmdsize;
    }
    return false;
}

// 统计 actors 数组：返回有效指针数 / 去重后的数量 / 前 4 个
static void inspect_actors(uintptr_t actors, int num,
                           int *valid, int *uniq, uintptr_t *first4) {
    *valid = 0; *uniq = 0;
    for (int i = 0; i < 4; i++) first4[i] = 0;
    int n = num > 200 ? 200 : num;
    uintptr_t seen[8] = {0}; int nseen = 0;
    for (int i = 0; i < n; i++) {
        uintptr_t a = 0;
        if (!safe_ptr(actors + (uintptr_t)i * 8, &a)) continue;
        if (!in_range(a)) continue;
        (*valid)++;
        bool dup = false;
        for (int k = 0; k < nseen; k++) if (seen[k] == a) { dup = true; break; }
        if (!dup) { if (nseen < 8) seen[nseen++] = a; (*uniq)++; }
        if (i < 4) first4[i] = a;
    }
}

static void diagnose(void) {
    uintptr_t start = 0, size = 0;
    if (!data_segment(&start, &size)) { LOG(@"没找到 __DATA"); return; }
    LOG(@"__DATA: base=0x%lx size=0x%lx", (unsigned long)start, (unsigned long)size);

    int cand = 0;
    uintptr_t scanned = 0;

    for (uintptr_t addr = start; addr + 8 < start + size && cand < 6; addr += 8) {
        scanned++;
        uintptr_t p = 0;
        if (!safe_ptr(addr, &p)) continue;
        if (!in_range(p)) continue;

        uintptr_t vtable = 0;
        if (!safe_ptr(p, &vtable)) continue;
        if (!in_range(vtable)) continue;      // UObject 开头就是 vtable

        for (int loff = 0x80; loff <= 0x140; loff += 8) {
            uintptr_t level = 0;
            if (!safe_ptr(p + (uintptr_t)loff, &level)) break;
            if (!in_range(level)) continue;

            uintptr_t lvtable = 0;
            if (!safe_ptr(level, &lvtable)) continue;
            if (!in_range(lvtable)) continue;

            uintptr_t actors = 0;
            if (!safe_ptr(level + 0xA0, &actors)) continue;
            int32_t num = 0;
            if (!safe_i32(level + 0xA8, &num)) continue;
            if (!in_range(actors) || num < 20 || num > 40000) continue;

            int valid = 0, uniq = 0;
            uintptr_t first4[4] = {0};
            inspect_actors(actors, num, &valid, &uniq, first4);
            if (valid < 10) continue;

            cand++;
            LOG(@"---- 候选#%d ----", cand);
            LOG(@"  槽位=0x%lx  world=0x%lx  vtable=0x%lx",
                (unsigned long)addr, (unsigned long)p, (unsigned long)vtable);
            LOG(@"  level=0x%lx (偏移0x%x)  lvtable=0x%lx  actors=0x%lx num=%d",
                (unsigned long)level, loff, (unsigned long)lvtable,
                (unsigned long)actors, num);
            LOG(@"  有效指针=%d/%d  去重后=%d", valid, num > 200 ? 200 : num, uniq);
            LOG(@"  actor[0..3]=0x%lx 0x%lx 0x%lx 0x%lx",
                (unsigned long)first4[0], (unsigned long)first4[1],
                (unsigned long)first4[2], (unsigned long)first4[3]);

            // 如果去重数高，这很可能就是真数组，进一步 dump 一个 actor
            if (uniq > valid * 0.9 && cand <= 2) {
                uintptr_t a0 = first4[0];
                if (in_range(a0)) {
                    uintptr_t avt = 0;
                    safe_ptr(a0, &avt);
                    LOG(@"  ▸ actor[0]=0x%lx vtable=0x%lx", (unsigned long)a0, (unsigned long)avt);
                    // 列出 actor 里 0x0~0x900 范围内所有像指针的字段
                    int printed = 0;
                    for (int off = 0x8; off <= 0x900 && printed < 12; off += 8) {
                        uintptr_t v = 0;
                        if (!safe_ptr(a0 + (uintptr_t)off, &v)) continue;
                        if (!in_range(v)) continue;
                        uintptr_t sub_vt = 0;
                        if (!safe_ptr(v, &sub_vt)) continue;
                        if (!in_range(sub_vt)) continue;
                        LOG(@"    +0x%03x -> 0x%lx  (vtable=0x%lx)", off,
                            (unsigned long)v, (unsigned long)sub_vt);
                        printed++;
                    }
                }
            }
            break;   // 同一 world 只报第一个可用的 level 偏移
        }
    }
    LOG(@"诊断结束：扫描 %lu 项，候选 %d 个", (unsigned long)scanned, cand);
}

__attribute__((constructor))
static void radar_init(void) {
    LOG(@"Radar.dylib v5(诊断) 已注入 pid=%d", getpid());
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        sleep(12);          // 等游戏进大厅/对局
        @autoreleasepool { diagnose(); }
        sleep(20);
        @autoreleasepool { diagnose(); }
        LOG(@"诊断完成");
    });
}
