/**
 * 目录比较相关的数据模型。
 */
export enum EntryStatus {
  Added = 0,
  Removed = 1,
  Modified = 2,
  Identical = 3,
  Unknown = 4
}

export class DirEntry {
  private static nextId: number = 1;

  id: number = 0;
  relativePath: string = '';
  status: EntryStatus = EntryStatus.Identical;
  leftPath: string = '';
  rightPath: string = '';
  leftSize: number = -1;
  rightSize: number = -1;
  note: string = '';

  static of(relativePath: string, status: EntryStatus, leftPath: string, rightPath: string,
    leftSize: number, rightSize: number, note: string): DirEntry {
    const entry = new DirEntry();
    entry.id = DirEntry.nextId;
    DirEntry.nextId += 1;
    entry.relativePath = relativePath;
    entry.status = status;
    entry.leftPath = leftPath;
    entry.rightPath = rightPath;
    entry.leftSize = leftSize;
    entry.rightSize = rightSize;
    entry.note = note;
    return entry;
  }

  get statusGlyph(): string {
    if (this.status === EntryStatus.Added) {
      return '+';
    }
    if (this.status === EntryStatus.Removed) {
      return '−';
    }
    if (this.status === EntryStatus.Modified) {
      return '≠';
    }
    if (this.status === EntryStatus.Unknown) {
      return '?';
    }
    return '=';
  }

  get statusLabel(): string {
    if (this.status === EntryStatus.Added) {
      return '仅右侧';
    }
    if (this.status === EntryStatus.Removed) {
      return '仅左侧';
    }
    if (this.status === EntryStatus.Modified) {
      return '已修改';
    }
    if (this.status === EntryStatus.Unknown) {
      return '未比较';
    }
    return '相同';
  }
}

export class DirCompareResult {
  leftRoot: string = '';
  rightRoot: string = '';
  leftRootPath: string = '';
  rightRootPath: string = '';
  entries: Array<DirEntry> = [];

  added: number = 0;
  removed: number = 0;
  modified: number = 0;
  identical: number = 0;
  unknown: number = 0;

  error: string = '';
  warning: string = '';

  get total(): number {
    return this.entries.length;
  }

  get changed(): number {
    return this.added + this.removed + this.modified;
  }
}

export class ScanResult {
  files: Array<string> = [];
  rootPath: string = '';
  truncated: boolean = false;
  error: string = '';

  static of(files: Array<string>, rootPath: string, truncated: boolean, error: string): ScanResult {
    const result = new ScanResult();
    result.files = files;
    result.rootPath = rootPath;
    result.truncated = truncated;
    result.error = error;
    return result;
  }
}
