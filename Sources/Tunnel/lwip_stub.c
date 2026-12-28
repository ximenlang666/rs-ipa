/* 占位实现：让工程可以先编译出包、先跑通签名与安装流程。
 * 真正接管流量时，把这个文件换成 lwIP 胶水：
 *   - 把 lwip/src/** 加入本 Target
 *   - 用 tcp_new / tcp_bind / tcp_listen_with_backlog 起监听（或直接 tcp_connect 出站）
 *   - netif->output 里把 pbuf 交给 NEPacketTunnelFlow.writePackets
 *   - 每条核内连接生成一个 handle，回调 rsw_on_flow(handle, host, port) 让 Swift 去 dial
 */
#include "Bridge.h"
#include <stdio.h>
#include <string.h>

/* 由 Swift 的 @_cdecl 提供，故只在 C 内部声明 */
extern void rsw_on_flow(uint32_t handle, const char *host, uint32_t port);
extern void rsw_on_log(const char *msg);

static void logline(const char *s) {
    rsw_on_log(s);
}

void rsw_stack_start(void) {
    logline("lwIP 尚未接入：隧道处于空转状态（当前为占位实现）");
}

void rsw_stack_stop(void) {
    logline("stack stop");
}

int32_t rsw_stack_write(uint32_t handle, const uint8_t *data, int32_t len) {
    (void)handle;
    (void)data;
    return len;
}

void rsw_stack_close(uint32_t handle) {
    (void)handle;
}
