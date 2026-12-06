/**
 * 显示设置。字号通过 PersistentStorage 保存，重启应用后仍然生效。
 */
export class FontSettings {
  static readonly KEY: string = 'diffFontSize';
  static readonly DEFAULT_SIZE: number = 12;
  static readonly MIN_SIZE: number = 9;
  static readonly MAX_SIZE: number = 22;

  /**
   * 绑定持久化字号。需要在差异视图创建前调用。
   */
  static ensurePersisted(): void {
    try {
      PersistentStorage.persistProp(FontSettings.KEY, FontSettings.DEFAULT_SIZE);
    } catch (e) {
      // 持久化不可用时使用内存中的默认值，不影响比较功能。
    }
  }

  static clamp(value: number): number {
    if (value < FontSettings.MIN_SIZE) {
      return FontSettings.MIN_SIZE;
    }
    if (value > FontSettings.MAX_SIZE) {
      return FontSettings.MAX_SIZE;
    }
    return Math.round(value);
  }
}

/**
 * 二进制差异视图的布局设置。
 * 每行固定显示 4 组，每组字节数可配置并持久化。
 */
export class BinarySettings {
  static readonly KEY: string = 'binaryGroupSize';
  static readonly DEFAULT_GROUP_SIZE: number = 4;
  static readonly GROUPS_PER_ROW: number = 4;
  static readonly GROUP_OPTIONS: Array<number> = [1, 2, 4, 8];

  static ensurePersisted(): void {
    try {
      PersistentStorage.persistProp(BinarySettings.KEY, BinarySettings.DEFAULT_GROUP_SIZE);
    } catch (e) {
      // 持久化不可用时使用内存中的默认值。
    }
  }

  static normalize(value: number): number {
    if (BinarySettings.GROUP_OPTIONS.indexOf(value) >= 0) {
      return value;
    }
    if (value <= 1) {
      return 1;
    }
    if (value <= 2) {
      return 2;
    }
    if (value <= 4) {
      return 4;
    }
    return 8;
  }

  static bytesPerRow(groupSize: number): number {
    return BinarySettings.normalize(groupSize) * BinarySettings.GROUPS_PER_ROW;
  }
}
