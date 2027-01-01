/**
 * 主机移除后的缓存清理判断（对齐上游 #1171）。
 *
 * 只比较「上一次设备列表」与「本次设备列表」的 deviceId：
 * - 两次都为空/第一次加载（previous 为空）不动，避免刚启动时误清；
 * - 本次列表为空（网络异常/服务器返回空）也不清，避免把全部主机缓存抹掉。
 */
export function removedHostIds(previousIds: string[], nextIds: string[]): string[] {
  if (previousIds.length === 0 || nextIds.length === 0) {
    return [];
  }
  const keep: Set<string> = new Set<string>();
  for (const id of nextIds) {
    if (id.length > 0) {
      keep.add(id);
    }
  }
  const removed: string[] = [];
  for (const id of previousIds) {
    if (id.length > 0 && !keep.has(id)) {
      removed.push(id);
    }
  }
  return removed;
}
