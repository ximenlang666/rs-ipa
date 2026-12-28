#ifndef RSW_BRIDGE_H
#define RSW_BRIDGE_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/* ---- 由 C 侧（lwIP 胶水）实现，Swift 侧调用 ---- */
void    rsw_stack_start(void);
void    rsw_stack_stop(void);
int32_t rsw_stack_write(uint32_t handle, const uint8_t *data, int32_t len);
void    rsw_stack_close(uint32_t handle);

/* ---- 由 Swift 侧（@_cdecl）实现，C 侧调用 ----
 * 这里刻意不写 extern 声明：Swift 已经用 @_cdecl 定义了同名符号，
 * 在桥接头里再声明一次会让编译器认为存在两个实体。
 * C 文件里要用时，在 .c 内部自行声明即可。
 *
 *   void rsw_on_flow(uint32_t handle, const char *host, uint32_t port);
 *   void rsw_on_log(const char *msg);
 */

#ifdef __cplusplus
}
#endif

#endif /* RSW_BRIDGE_H */
