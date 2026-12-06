/**
 * 通用格式化/路径辅助函数。
 */
export class Format {
  static size(bytes: number): string {
    if (bytes < 0) {
      return '未知';
    }
    if (bytes < 1024) {
      return `${bytes} B`;
    }
    const kb: number = bytes / 1024;
    if (kb < 1024) {
      return `${Format.trim(kb)} KB`;
    }
    const mb: number = kb / 1024;
    if (mb < 1024) {
      return `${Format.trim(mb)} MB`;
    }
    return `${Format.trim(mb / 1024)} GB`;
  }

  static trim(value: number): string {
    const rounded: number = Math.round(value * 10) / 10;
    if (Math.abs(rounded - Math.round(rounded)) < 0.001) {
      return `${Math.round(rounded)}`;
    }
    return `${rounded}`;
  }

  static joinPath(root: string, relative: string): string {
    if (root.length === 0) {
      return relative;
    }
    if (root.endsWith('/')) {
      return root + relative;
    }
    return `${root}/${relative}`;
  }

  static basename(path: string): string {
    if (path.length === 0) {
      return '';
    }
    let value: string = path;
    if (value.endsWith('/')) {
      value = value.substring(0, value.length - 1);
    }
    const index: number = value.lastIndexOf('/');
    if (index >= 0 && index < value.length - 1) {
      return value.substring(index + 1);
    }
    return value;
  }

  static dirname(path: string): string {
    if (path.length === 0) {
      return '';
    }
    let value: string = path;
    if (value.endsWith('/')) {
      value = value.substring(0, value.length - 1);
    }
    const index: number = value.lastIndexOf('/');
    if (index > 0) {
      return value.substring(0, index);
    }
    return '';
  }

  static lineNo(value: number): string {
    return value > 0 ? `${value}` : '';
  }

  static count(value: number): string {
    return `${value}`;
  }
}
