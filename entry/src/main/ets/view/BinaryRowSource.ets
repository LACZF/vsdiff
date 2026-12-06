import { fileIo as fs } from '@kit.CoreFileKit';
import { BinarySettings } from '../common/Settings';
import { BinaryByte, BinaryRange, BinaryRow, FileDiff } from '../model/DiffModels';

const CHUNK_SIZE: number = 64 * 1024;
const CHUNK_CACHE_LIMIT: number = 4;

/**
 * 按需读取文件的固定大小缓存。滚动到新的区域时只读取当前块，
 * 不再把整个二进制文件复制到 ArkTS 数组里。
 */
class BinaryChunkReader {
  private fd: number = -1;
  private size: number = 0;
  private cache: Map<number, Uint8Array> = new Map<number, Uint8Array>();
  private cacheOrder: Array<number> = [];

  constructor(ref: string, size: number) {
    this.size = size;
    if (ref.length === 0 || size <= 0) {
      return;
    }
    try {
      this.fd = fs.openSync(ref, fs.OpenMode.READ_ONLY).fd;
    } catch (e) {
      this.fd = -1;
    }
  }

  /**
   * 返回固定长度数组；超出文件末尾的部分保持 0，调用方用文件大小判断 present。
   */
  read(offset: number, count: number): Uint8Array {
    const result: Uint8Array = new Uint8Array(count);
    let position: number = offset;
    let target: number = 0;
    const end: number = Math.min(offset + count, this.size);
    while (position < end) {
      const chunkIndex: number = Math.floor(position / CHUNK_SIZE);
      const chunk: Uint8Array = this.loadChunk(chunkIndex);
      if (chunk.length === 0) {
        break;
      }
      const chunkStart: number = chunkIndex * CHUNK_SIZE;
      const local: number = position - chunkStart;
      if (local < 0 || local >= chunk.length) {
        break;
      }
      const copyLength: number = Math.min(end - position, chunk.length - local);
      result.set(chunk.subarray(local, local + copyLength), target);
      position += copyLength;
      target += copyLength;
    }
    return result;
  }

  private loadChunk(index: number): Uint8Array {
    const cached: Uint8Array | undefined = this.cache.get(index);
    if (cached !== undefined) {
      return cached;
    }
    if (this.fd < 0) {
      return new Uint8Array(0);
    }
    const start: number = index * CHUNK_SIZE;
    const length: number = Math.min(CHUNK_SIZE, this.size - start);
    if (length <= 0) {
      return new Uint8Array(0);
    }

    let bytes: Uint8Array = new Uint8Array(0);
    try {
      const buffer: ArrayBuffer = new ArrayBuffer(length);
      const readLength: number = fs.readSync(this.fd, buffer, {
        offset: start,
        length: length
      });
      if (readLength > 0) {
        bytes = new Uint8Array(buffer, 0, readLength);
      }
    } catch (e) {
      bytes = new Uint8Array(0);
    }
    if (bytes.length === 0) {
      return bytes;
    }

    this.cache.set(index, bytes);
    this.cacheOrder.push(index);
    while (this.cacheOrder.length > CHUNK_CACHE_LIMIT) {
      const oldest: number | undefined = this.cacheOrder.shift();
      if (oldest === undefined) {
        break;
      }
      this.cache.delete(oldest);
    }
    return bytes;
  }

  dispose(): void {
    if (this.fd >= 0) {
      try {
        fs.closeSync(this.fd);
      } catch (e) {
        // 忽略关闭失败。
      }
    }
    this.fd = -1;
    this.cache.clear();
    this.cacheOrder = [];
  }
}

/**
 * 二进制视图的虚拟数据源。
 * “完整文件”模式按当前每行字节数（默认每组 4 字节、每行 4 组）映射到文件偏移；
 * “仅差异”模式映射到差异区块覆盖的行。只有可见行才会生成 BinaryRow，并只读取对应的文件块。
 */
export class BinaryRowSource implements IDataSource {
  private listeners: Array<DataChangeListener> = [];
  private left: BinaryChunkReader = new BinaryChunkReader('', 0);
  private right: BinaryChunkReader = new BinaryChunkReader('', 0);
  private leftRef: string = '';
  private rightRef: string = '';
  private leftSize: number = 0;
  private rightSize: number = 0;
  private maxSize: number = 0;
  private onlyChanges: boolean = false;
  private bytesPerRow: number = BinarySettings.bytesPerRow(BinarySettings.DEFAULT_GROUP_SIZE);
  private ranges: Array<BinaryRange> = [];
  private rangeStarts: Array<number> = [];
  private rangeRowOffsets: Array<number> = [];
  private rangeRowCounts: Array<number> = [];
  private rowCount: number = 0;

  configure(session: FileDiff, onlyChanges: boolean, groupSize: number): void {
    if (this.leftRef !== session.binaryLeftRef || this.rightRef !== session.binaryRightRef ||
      this.leftSize !== session.binaryLeftSize || this.rightSize !== session.binaryRightSize) {
      this.disposeReaders();
      this.leftRef = session.binaryLeftRef;
      this.rightRef = session.binaryRightRef;
      this.leftSize = session.binaryLeftSize;
      this.rightSize = session.binaryRightSize;
      this.left = new BinaryChunkReader(this.leftRef, this.leftSize);
      this.right = new BinaryChunkReader(this.rightRef, this.rightSize);
    }
    this.maxSize = Math.max(this.leftSize, this.rightSize);
    this.onlyChanges = onlyChanges;
    this.bytesPerRow = BinarySettings.bytesPerRow(groupSize);
    this.ranges = session.binaryRanges;
    this.rebuildIndexes();
    this.notifyReload();
  }

  private rebuildIndexes(): void {
    this.rangeStarts = [];
    this.rangeRowOffsets = [];
    this.rangeRowCounts = [];
    if (!this.onlyChanges) {
      this.rowCount = Math.ceil(this.maxSize / this.bytesPerRow);
      return;
    }

    let total: number = 0;
    for (let i = 0; i < this.ranges.length; i++) {
      const range: BinaryRange = this.ranges[i];
      const firstRow: number = Math.floor(range.offset / this.bytesPerRow);
      const lastRow: number = Math.floor((range.offset + Math.max(range.span, 1) - 1) / this.bytesPerRow);
      const count: number = lastRow - firstRow + 1;
      if (count <= 0) {
        continue;
      }
      this.rangeStarts.push(total);
      this.rangeRowOffsets.push(firstRow * this.bytesPerRow);
      this.rangeRowCounts.push(count);
      total += count;
    }
    this.rowCount = total;
  }

  totalCount(): number {
    return this.rowCount;
  }

  getData(index: number): BinaryRow {
    if (index < 0 || index >= this.rowCount) {
      return this.emptyRow();
    }
    let rowOffset: number = 0;
    if (this.onlyChanges) {
      const rangeIndex: number = this.findRange(index);
      if (rangeIndex < 0) {
        return this.emptyRow();
      }
      rowOffset = this.rangeRowOffsets[rangeIndex] +
        (index - this.rangeStarts[rangeIndex]) * this.bytesPerRow;
    } else {
      rowOffset = index * this.bytesPerRow;
    }
    return this.buildRow(rowOffset);
  }

  private findRange(index: number): number {
    let low: number = 0;
    let high: number = this.rangeStarts.length - 1;
    while (low <= high) {
      const middle: number = Math.floor((low + high) / 2);
      const start: number = this.rangeStarts[middle];
      const end: number = start + this.rangeRowCounts[middle];
      if (index < start) {
        high = middle - 1;
      } else if (index >= end) {
        low = middle + 1;
      } else {
        return middle;
      }
    }
    return -1;
  }

  private buildRow(rowOffset: number): BinaryRow {
    const leftRaw: Uint8Array = this.left.read(rowOffset, this.bytesPerRow);
    const rightRaw: Uint8Array = this.right.read(rowOffset, this.bytesPerRow);
    const leftBytes: Array<BinaryByte> = [];
    const rightBytes: Array<BinaryByte> = [];
    let leftChanged: boolean = false;
    let rightChanged: boolean = false;
    let rowChanged: boolean = false;

    for (let i = 0; i < this.bytesPerRow; i++) {
      const position: number = rowOffset + i;
      const leftPresent: boolean = position < this.leftSize;
      const rightPresent: boolean = position < this.rightSize;
      const leftValue: number = leftPresent ? leftRaw[i] : 0;
      const rightValue: number = rightPresent ? rightRaw[i] : 0;
      const changed: boolean = leftPresent !== rightPresent ||
        (leftPresent && rightPresent && leftValue !== rightValue);
      if (changed) {
        rowChanged = true;
        if (leftPresent) {
          leftChanged = true;
        }
        if (rightPresent) {
          rightChanged = true;
        }
      }
      leftBytes.push(BinaryByte.of(leftValue, leftPresent, changed));
      rightBytes.push(BinaryByte.of(rightValue, rightPresent, changed));
    }

    return BinaryRow.of(rowOffset, leftBytes, rightBytes, leftChanged, rightChanged, rowChanged);
  }

  private emptyRow(): BinaryRow {
    const bytes: Array<BinaryByte> = [];
    for (let i = 0; i < this.bytesPerRow; i++) {
      bytes.push(BinaryByte.of(0, false, false));
    }
    return BinaryRow.of(0, bytes, bytes.slice(), false, false, false);
  }

  /**
   * 跳转位置使用当前列表的显示下标：完整文件模式为文件行号，
   * 仅差异模式为对应区块在过滤后列表中的第一行。
   */
  changeIndexes(): Array<number> {
    const indexes: Array<number> = [];
    for (let i = 0; i < this.ranges.length; i++) {
      let index: number = 0;
      if (this.onlyChanges) {
        if (i >= this.rangeStarts.length) {
          break;
        }
        index = this.rangeStarts[i];
      } else {
        index = Math.floor(this.ranges[i].offset / this.bytesPerRow);
      }
      if (index < 0 || index >= this.rowCount) {
        continue;
      }
      if (indexes.length === 0 || indexes[indexes.length - 1] !== index) {
        indexes.push(index);
      }
    }
    return indexes;
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    if (this.listeners.indexOf(listener) < 0) {
      this.listeners.push(listener);
    }
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    const index: number = this.listeners.indexOf(listener);
    if (index >= 0) {
      this.listeners.splice(index, 1);
    }
  }

  private notifyReload(): void {
    for (let i = 0; i < this.listeners.length; i++) {
      this.listeners[i].onDataReloaded();
    }
  }

  dispose(): void {
    this.disposeReaders();
    this.listeners = [];
    this.ranges = [];
    this.rangeStarts = [];
    this.rangeRowOffsets = [];
    this.rangeRowCounts = [];
    this.rowCount = 0;
    this.maxSize = 0;
    this.leftSize = 0;
    this.rightSize = 0;
    this.leftRef = '';
    this.rightRef = '';
  }

  private disposeReaders(): void {
    this.left.dispose();
    this.right.dispose();
  }
}
