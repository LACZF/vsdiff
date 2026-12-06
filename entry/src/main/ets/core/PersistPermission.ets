import { BusinessError } from '@kit.BasicServicesKit';
import { fileShare } from '@kit.CoreFileKit';

/**
 * 文件/文件夹 URI 的持久化授权。
 *
 * Picker 返回的 URI 只带临时读写权限，应用进程退出或设备重启后即失效，
 * 因此历史记录里的路径在重启后无法直接读取。应用在写入历史记录时把临时授权
 * 转成持久授权，并在每次从历史读取前激活；设备不支持该能力时退化为临时授权，
 * 行为与之前一致。
 */
export class PersistPermission {
  static readonly CAPABILITY: string = 'SystemCapability.FileManagement.AppFileService.FolderAuthorization';

  static supported(): boolean {
    return canIUse(PersistPermission.CAPABILITY);
  }

  /**
   * 尽力把临时授权持久化。必须在临时授权仍然有效时调用，
   * 例如刚完成比较、准备写入历史记录时。已经持久化过的 URI 会跳过。
   */
  static persist(refs: Array<string>): void {
    const policies: Array<fileShare.PolicyInfo> = PersistPermission.policies(refs);
    if (policies.length === 0) {
      return;
    }
    PersistPermission.applyPersist(policies);
  }

  /**
   * 激活已持久化的授权。应用或设备重启后持久授权未加载到内存，
   * 必须先激活才能用 URI 访问文件。返回是否激活了至少一个 URI。
   */
  static async activate(refs: Array<string>): Promise<boolean> {
    const policies: Array<fileShare.PolicyInfo> = PersistPermission.policies(refs);
    if (policies.length === 0) {
      return false;
    }
    try {
      const states: Array<boolean> = await fileShare.checkPersistentPermission(policies);
      const pending: Array<fileShare.PolicyInfo> = PersistPermission.select(policies, states, true);
      if (pending.length === 0) {
        return false;
      }
      await fileShare.activatePermission(pending);
      return true;
    } catch (error) {
      const err = error as BusinessError;
      console.error(`activatePermission failed: ${err.code} ${err.message}`);
      return false;
    }
  }

  private static async applyPersist(policies: Array<fileShare.PolicyInfo>): Promise<void> {
    try {
      const states: Array<boolean> = await fileShare.checkPersistentPermission(policies);
      const pending: Array<fileShare.PolicyInfo> = PersistPermission.select(policies, states, false);
      if (pending.length === 0) {
        return;
      }
      await fileShare.persistPermission(pending);
    } catch (error) {
      // 持久化失败不影响当前比较；重启后打开该记录时会提示需要重新选择。
      const err = error as BusinessError;
      console.error(`persistPermission failed: ${err.code} ${err.message}`);
    }
  }

  /**
   * 按持久化状态筛选策略：wantPersisted 为 true 取已持久化的，false 取尚未持久化的。
   */
  private static select(policies: Array<fileShare.PolicyInfo>, states: Array<boolean>,
    wantPersisted: boolean): Array<fileShare.PolicyInfo> {
    const result: Array<fileShare.PolicyInfo> = [];
    for (let i = 0; i < policies.length && i < states.length; i++) {
      if (states[i] === wantPersisted) {
        result.push(policies[i]);
      }
    }
    return result;
  }

  /**
   * 只处理 Picker 返回的 file:// URI；沙箱路径和空引用不参与持久化。
   */
  private static policies(refs: Array<string>): Array<fileShare.PolicyInfo> {
    const result: Array<fileShare.PolicyInfo> = [];
    if (!PersistPermission.supported()) {
      return result;
    }
    for (let i = 0; i < refs.length; i++) {
      const ref: string = refs[i];
      if (ref.length === 0 || !ref.startsWith('file://')) {
        continue;
      }
      const policy: fileShare.PolicyInfo = {
        uri: ref,
        operationMode: fileShare.OperationMode.READ_MODE | fileShare.OperationMode.WRITE_MODE
      };
      result.push(policy);
    }
    return result;
  }
}
