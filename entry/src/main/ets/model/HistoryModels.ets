/**
 * 历史记录类型。
 */
export enum HistoryKind {
  File = 0,
  Directory = 1,
  Text = 2
}

/**
 * 一次比较的历史记录。只保存重新打开所需的最少信息。
 */
export class HistoryRecord {
  id: string = '';
  kind: HistoryKind = HistoryKind.File;
  timestamp: number = 0;

  leftLabel: string = '';
  rightLabel: string = '';
  leftDetail: string = '';
  rightDetail: string = '';
  leftRef: string = '';
  rightRef: string = '';
  leftText: string = '';
  rightText: string = '';
  leftPreview: string = '';
  rightPreview: string = '';

  summary: string = '';
  added: number = 0;
  removed: number = 0;
  modified: number = 0;
  unchanged: number = 0;
  total: number = 0;

  isBinary: boolean = false;
  binaryEqual: boolean = false;
  binaryDiffBytes: number = 0;
  warning: string = '';
  reopenable: boolean = true;

  get kindLabel(): string {
    if (this.kind === HistoryKind.Directory) {
      return '目录';
    }
    if (this.kind === HistoryKind.Text) {
      return '文本';
    }
    return '文件';
  }

  get kindGlyph(): string {
    if (this.kind === HistoryKind.Directory) {
      return '⊞';
    }
    if (this.kind === HistoryKind.Text) {
      return '≡';
    }
    return '⇄';
  }
}
