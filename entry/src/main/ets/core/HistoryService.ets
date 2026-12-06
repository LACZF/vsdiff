import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { FileDiff } from '../model/DiffModels';
import { DirCompareResult } from '../model/DirModels';
import { HistoryKind, HistoryRecord } from '../model/HistoryModels';
import { PersistPermission } from './PersistPermission';

/**
 * 历史记录持久化。数据保存在应用沙箱的 history.json 中，
 * 只保留最近若干条记录，避免无限增长。
 */
export class HistoryService {
  static readonly MAX_RECORDS: number = 30;
  static readonly MAX_TEXT_CHARS: number = 32 * 1024;
  static readonly VERSION_KEY: string = 'historyVersion';

  private static storePath: string = '';
  private static sequence: number = 0;

  static init(context: common.Context): void {
    HistoryService.storePath = `${context.filesDir}/history.json`;
    AppStorage.setOrCreate(HistoryService.VERSION_KEY, 0);
  }

  static load(): Array<HistoryRecord> {
    if (HistoryService.storePath.length === 0) {
      return [];
    }
    try {
      fs.accessSync(HistoryService.storePath);
    } catch (e) {
      return [];
    }
    try {
      const text: string = fs.readTextSync(HistoryService.storePath);
      if (text.length === 0) {
        return [];
      }
      const source: Array<HistoryRecord> = JSON.parse(text) as Array<HistoryRecord>;
      if (!Array.isArray(source)) {
        return [];
      }
      const records: Array<HistoryRecord> = [];
      for (let i = 0; i < source.length && records.length < HistoryService.MAX_RECORDS; i++) {
        records.push(HistoryService.normalize(source[i]));
      }
      return records;
    } catch (e) {
      return [];
    }
  }

  /**
   * 追加一条文件比较记录，返回记录 id。调用方可以保存这个 id，
   * 之后用替换的方式更新同一条记录，而不是在历史里堆出多条。
   */
  static addFile(diff: FileDiff, leftRef: string, rightRef: string): string {
    const record = new HistoryRecord();
    record.id = HistoryService.nextId();
    record.kind = HistoryKind.File;
    record.timestamp = Date.now();
    record.leftLabel = diff.leftLabel;
    record.rightLabel = diff.rightLabel;
    record.leftDetail = diff.leftDetail;
    record.rightDetail = diff.rightDetail;
    record.leftRef = leftRef;
    record.rightRef = rightRef;
    record.added = diff.stats.added;
    record.removed = diff.stats.removed;
    record.modified = diff.stats.modified;
    record.unchanged = diff.stats.unchanged;
    record.isBinary = diff.isBinary;
    record.binaryEqual = diff.binaryEqual;
    record.binaryDiffBytes = diff.binaryDiffBytes;
    record.warning = diff.warning;
    if (diff.isBinary) {
      if (diff.leftMissing || diff.rightMissing) {
        record.summary = '仅一侧存在';
      } else if (diff.binaryEqual) {
        record.summary = '二进制内容相同';
      } else if (diff.binaryDiffBytes > 0) {
        record.summary = `${diff.binaryDiffBytes} 字节不同`;
      } else {
        record.summary = '二进制内容存在差异';
      }
    } else if (diff.stats.changed > 0) {
      record.summary = `${diff.stats.changed} 处差异`;
    } else {
      record.summary = '内容相同';
    }
    HistoryService.store(record);
    // 记录里保存的是 Picker 的临时 URI。要让记录在应用重启后仍能打开，
    // 必须在临时授权仍有效时转成持久化授权。
    PersistPermission.persist([record.leftRef, record.rightRef]);
    return record.id;
  }

  static addText(diff: FileDiff, leftText: string, rightText: string): void {
    const record = new HistoryRecord();
    record.id = HistoryService.nextId();
    record.kind = HistoryKind.Text;
    record.timestamp = Date.now();
    record.leftLabel = diff.leftLabel;
    record.rightLabel = diff.rightLabel;
    record.leftDetail = diff.leftDetail;
    record.rightDetail = diff.rightDetail;
    record.added = diff.stats.added;
    record.removed = diff.stats.removed;
    record.modified = diff.stats.modified;
    record.unchanged = diff.stats.unchanged;
    record.warning = diff.warning;
    record.summary = diff.stats.changed > 0 ? `${diff.stats.changed} 处差异` : '内容相同';
    record.leftPreview = HistoryService.previewText(leftText);
    record.rightPreview = HistoryService.previewText(rightText);
    if (leftText.length <= HistoryService.MAX_TEXT_CHARS &&
      rightText.length <= HistoryService.MAX_TEXT_CHARS) {
      record.leftText = leftText;
      record.rightText = rightText;
    } else {
      record.reopenable = false;
    }
    HistoryService.store(record);
  }

  static addDirectory(result: DirCompareResult, leftRef: string, rightRef: string,
    leftName: string, rightName: string): void {
    const record = new HistoryRecord();
    record.id = HistoryService.nextId();
    record.kind = HistoryKind.Directory;
    record.timestamp = Date.now();
    record.leftLabel = leftName;
    record.rightLabel = rightName;
    record.leftDetail = `${result.total} 个文件`;
    record.rightDetail = `${result.total} 个文件`;
    record.leftRef = leftRef;
    record.rightRef = rightRef;
    record.added = result.added;
    record.removed = result.removed;
    record.modified = result.modified;
    record.unchanged = result.identical;
    record.total = result.total;
    record.warning = result.warning;
    record.summary = result.changed > 0 ? `${result.changed} 处差异` : '无差异';
    HistoryService.store(record);
    PersistPermission.persist([record.leftRef, record.rightRef]);
  }

  static delete(id: string): void {
    const records: Array<HistoryRecord> = HistoryService.load();
    const kept: Array<HistoryRecord> = [];
    for (let i = 0; i < records.length; i++) {
      if (records[i].id !== id) {
        kept.push(records[i]);
      }
    }
    HistoryService.save(kept);
    HistoryService.notifyChanged();
  }

  static clear(): void {
    HistoryService.save([]);
    HistoryService.notifyChanged();
  }

  private static store(record: HistoryRecord): void {
    const records: Array<HistoryRecord> = HistoryService.load();
    const kept: Array<HistoryRecord> = [];
    // 文件和目录记录按左右路径去重，文本记录按左右内容去重；重复项移动到最前面。
    for (let i = 0; i < records.length; i++) {
      const item: HistoryRecord = records[i];
      const sameSource: boolean = item.kind === record.kind &&
        (record.kind === HistoryKind.Text ?
          item.leftText === record.leftText && item.rightText === record.rightText :
          item.leftRef === record.leftRef && item.rightRef === record.rightRef);
      if (!sameSource) {
        kept.push(item);
      }
    }
    kept.unshift(record);
    const limited: Array<HistoryRecord> = kept.length > HistoryService.MAX_RECORDS ?
      kept.slice(0, HistoryService.MAX_RECORDS) : kept;
    HistoryService.save(limited);
    HistoryService.notifyChanged();
  }

  private static save(records: Array<HistoryRecord>): void {
    if (HistoryService.storePath.length === 0) {
      return;
    }
    try {
      const file = fs.openSync(HistoryService.storePath,
        fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(file.fd, JSON.stringify(records));
      } finally {
        fs.closeSync(file);
      }
    } catch (e) {
      // 历史记录写入失败不应影响比较主流程。
    }
  }

  private static normalize(source: HistoryRecord): HistoryRecord {
    const record = new HistoryRecord();
    record.id = typeof source.id === 'string' ? source.id : '';
    record.kind = source.kind === HistoryKind.Directory || source.kind === HistoryKind.Text ?
      source.kind : HistoryKind.File;
    record.timestamp = typeof source.timestamp === 'number' ? source.timestamp : 0;
    record.leftLabel = typeof source.leftLabel === 'string' ? source.leftLabel : '';
    record.rightLabel = typeof source.rightLabel === 'string' ? source.rightLabel : '';
    record.leftDetail = typeof source.leftDetail === 'string' ? source.leftDetail : '';
    record.rightDetail = typeof source.rightDetail === 'string' ? source.rightDetail : '';
    record.leftRef = typeof source.leftRef === 'string' ? source.leftRef : '';
    record.rightRef = typeof source.rightRef === 'string' ? source.rightRef : '';
    record.leftText = typeof source.leftText === 'string' ? source.leftText : '';
    record.rightText = typeof source.rightText === 'string' ? source.rightText : '';
    record.leftPreview = typeof source.leftPreview === 'string' ? source.leftPreview : '';
    record.rightPreview = typeof source.rightPreview === 'string' ? source.rightPreview : '';
    record.summary = typeof source.summary === 'string' ? source.summary : '';
    record.added = typeof source.added === 'number' ? source.added : 0;
    record.removed = typeof source.removed === 'number' ? source.removed : 0;
    record.modified = typeof source.modified === 'number' ? source.modified : 0;
    record.unchanged = typeof source.unchanged === 'number' ? source.unchanged : 0;
    record.total = typeof source.total === 'number' ? source.total : 0;
    record.isBinary = typeof source.isBinary === 'boolean' ? source.isBinary : false;
    record.binaryEqual = typeof source.binaryEqual === 'boolean' ? source.binaryEqual : false;
    record.binaryDiffBytes = typeof source.binaryDiffBytes === 'number' ? source.binaryDiffBytes : 0;
    record.warning = typeof source.warning === 'string' ? source.warning : '';
    record.reopenable = typeof source.reopenable === 'boolean' ? source.reopenable : true;
    if (record.id.length === 0) {
      record.id = HistoryService.nextId();
    }
    return record;
  }

  private static previewText(text: string): string {
    const limited: string = text.length > 4096 ? text.substring(0, 4096) : text;
    const oneLine: string = limited.replace(/\s+/g, ' ').trim();
    if (oneLine.length === 0) {
      return '空文本';
    }
    return oneLine.length > 24 ? `${oneLine.substring(0, 24)}…` : oneLine;
  }

  private static nextId(): string {
    HistoryService.sequence += 1;
    return `${Date.now()}-${HistoryService.sequence}`;
  }

  private static notifyChanged(): void {
    const current: number = AppStorage.get<number>(HistoryService.VERSION_KEY) ?? 0;
    AppStorage.setOrCreate(HistoryService.VERSION_KEY, current + 1);
  }
}
