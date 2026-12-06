import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo as fs, fileUri, picker } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { FileDiff, LoadedBytes, LoadedText } from '../model/DiffModels';
import { DiffRowsResult, TextDiffEngine } from './TextDiff';
import { BinaryDiffEngine, BinaryDiffResult } from './BinaryDiff';
import { Format } from '../common/Format';

export class SelectedItem {
  uri: string = '';
  name: string = '';
  path: string = '';
  size: number = 0;
  isDirectory: boolean = false;

  static of(uri: string, name: string, path: string, size: number, isDirectory: boolean): SelectedItem {
    const item = new SelectedItem();
    item.uri = uri;
    item.name = name;
    item.path = path;
    item.size = size;
    item.isDirectory = isDirectory;
    return item;
  }

  get sizeText(): string {
    return this.isDirectory ? '文件夹' : Format.size(this.size);
  }
}

/**
 * 系统文件选择器封装。选择文件/文件夹均无需申请权限。
 */
export class PickerService {
  static async pickFile(context: common.UIAbilityContext): Promise<SelectedItem | undefined> {
    const options = new picker.DocumentSelectOptions();
    options.maxSelectNumber = 1;
    options.selectMode = picker.DocumentSelectMode.FILE;
    const documentPicker = new picker.DocumentViewPicker(context);
    const uris: Array<string> = await documentPicker.select(options);
    if (uris.length === 0) {
      return undefined;
    }
    return PickerService.toSelectedItem(uris[0], false);
  }

  static async pickFolder(context: common.UIAbilityContext): Promise<SelectedItem | undefined> {
    if (!canIUse('SystemCapability.FileManagement.UserFileService.FolderSelection')) {
      throw new Error('当前设备不支持文件夹选择');
    }
    const options = new picker.DocumentSelectOptions();
    options.maxSelectNumber = 1;
    options.selectMode = picker.DocumentSelectMode.FOLDER;
    const documentPicker = new picker.DocumentViewPicker(context);
    const uris: Array<string> = await documentPicker.select(options);
    if (uris.length === 0) {
      return undefined;
    }
    return PickerService.toSelectedItem(uris[0], true);
  }

  private static toSelectedItem(uri: string, isDirectory: boolean): SelectedItem {
    const path: string = FileService.uriToPath(uri);
    const name: string = FileService.displayName(uri);
    let size: number = 0;
    try {
      size = fs.statSync(uri).size;
    } catch (e) {
      size = -1;
    }
    return SelectedItem.of(uri, name, path, size, isDirectory);
  }
}

/**
 * 文件读取、二进制比较以及文本差异入口。
 */
export class FileService {
  static readonly MAX_TEXT_BYTES: number = 8 * 1024 * 1024;
  static readonly COMPARE_CHUNK: number = 64 * 1024;
  static readonly READ_CHUNK: number = 1024 * 1024;

  static uriToPath(uriOrPath: string): string {
    if (uriOrPath.length === 0) {
      return '';
    }
    if (!uriOrPath.startsWith('file://')) {
      return uriOrPath;
    }
    try {
      const fileUriObject = new fileUri.FileUri(uriOrPath);
      return fileUriObject.path;
    } catch (e) {
      return uriOrPath;
    }
  }

  static displayName(uriOrPath: string): string {
    if (uriOrPath.length === 0) {
      return '';
    }
    if (uriOrPath.startsWith('file://')) {
      try {
        const fileUriObject = new fileUri.FileUri(uriOrPath);
        return fileUriObject.name;
      } catch (e) {
        return Format.basename(uriOrPath);
      }
    }
    return Format.basename(uriOrPath);
  }

  static statSize(ref: string): number {
    if (ref.length === 0) {
      return -1;
    }
    try {
      return fs.statSync(ref).size;
    } catch (e) {
      return -1;
    }
  }

  static exists(ref: string): boolean {
    if (ref.length === 0) {
      return false;
    }
    try {
      fs.accessSync(ref);
      return true;
    } catch (e) {
      return false;
    }
  }

  /**
   * 将文件从一侧完整复制到另一侧。目标父目录不存在时自动创建，
   * 目标已存在时覆盖。返回空字符串表示成功。
   */
  static async copyFile(sourceRef: string, targetRef: string): Promise<string> {
    if (sourceRef.length === 0) {
      return '源文件不存在';
    }
    if (targetRef.length === 0) {
      return '目标路径为空';
    }
    if (FileService.uriToPath(sourceRef) === FileService.uriToPath(targetRef)) {
      return '源文件和目标文件相同';
    }
    let sourceFd: number = -1;
    let targetFd: number = -1;
    try {
      const stat = fs.statSync(sourceRef);
      if (stat.isDirectory()) {
        return '暂不支持直接复制文件夹';
      }
      FileService.ensureParentDirectory(targetRef);
      // 通过文件描述符复制，兼容 Picker 返回的 file:// URI。
      // 目标以 TRUNC 打开，确保覆盖后不会残留旧文件尾部。
      const sourceFile = fs.openSync(sourceRef, fs.OpenMode.READ_ONLY);
      sourceFd = sourceFile.fd;
      const targetFile = fs.openSync(targetRef,
        fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      targetFd = targetFile.fd;
      await fs.copyFile(sourceFd, targetFd);
      return '';
    } catch (e) {
      const error = e as BusinessError;
      return error.message.length > 0 ? error.message : '复制文件失败';
    } finally {
      if (sourceFd >= 0) {
        try {
          fs.closeSync(sourceFd);
        } catch (e) {
          sourceFd = -1;
        }
      }
      if (targetFd >= 0) {
        try {
          fs.closeSync(targetFd);
        } catch (e) {
          targetFd = -1;
        }
      }
    }
  }

  private static ensureParentDirectory(targetRef: string): void {
    const parent: string = Format.dirname(targetRef);
    if (parent.length === 0 || FileService.exists(parent)) {
      return;
    }
    try {
      fs.mkdirSync(parent, true);
      return;
    } catch (e) {
      if (FileService.exists(parent)) {
        return;
      }
      const parentPath: string = FileService.uriToPath(parent);
      if (parentPath.length === 0 || parentPath === parent) {
        throw e as Error;
      }
      try {
        fs.mkdirSync(parentPath, true);
      } catch (secondError) {
        if (!FileService.exists(parentPath)) {
          throw secondError as Error;
        }
      }
    }
  }

  /**
   * 读取原始字节。用于二进制比较和文本解码。
   */
  static readBytes(ref: string, maxBytes: number): LoadedBytes {
    const result = new LoadedBytes();
    if (ref.length === 0) {
      return result;
    }

    let fd: number = -1;
    try {
      const stat = fs.statSync(ref);
      result.size = stat.size;
      if (stat.size === 0) {
        return result;
      }
      const readSize: number = Math.min(stat.size, maxBytes);
      result.truncated = stat.size > maxBytes;

      const openFile = fs.openSync(ref, fs.OpenMode.READ_ONLY);
      fd = openFile.fd;
      // 分块读取。ReadOptions.offset 表示文件位置，而不是缓冲区偏移，
      // 因此先把每块读入临时缓冲区，再拼接到目标数组中。
      const target: Uint8Array = new Uint8Array(readSize);
      let total: number = 0;
      while (total < readSize) {
        const want: number = Math.min(FileService.READ_CHUNK, readSize - total);
        const chunk: ArrayBuffer = new ArrayBuffer(want);
        const readLength: number = fs.readSync(fd, chunk, {
          offset: total,
          length: want
        });
        if (readLength <= 0) {
          break;
        }
        target.set(new Uint8Array(chunk, 0, readLength), total);
        total += readLength;
      }
      if (total > 0) {
        result.bytes = target.subarray(0, total);
      }
    } catch (e) {
      const error = e as BusinessError;
      result.error = error.message.length > 0 ? error.message : '读取文件失败';
    } finally {
      if (fd >= 0) {
        try {
          fs.closeSync(fd);
        } catch (e) {
          fd = -1;
        }
      }
    }
    return result;
  }

  /**
   * 读取文本文件。支持 URI 与沙箱路径。
   */
  static readText(ref: string): LoadedText {
    const result = new LoadedText();
    if (ref.length === 0) {
      return result;
    }

    const raw: LoadedBytes = FileService.readBytes(ref, FileService.MAX_TEXT_BYTES);
    result.size = raw.size;
    result.truncated = raw.truncated;
    result.error = raw.error;
    const bytes: Uint8Array = raw.bytes;
    if (bytes.length === 0) {
      return result;
    }

    let contentStart: number = 0;
    if (bytes.length >= 3 && bytes[0] === 0xEF && bytes[1] === 0xBB && bytes[2] === 0xBF) {
      result.encoding = 'utf-8';
      result.bom = true;
      contentStart = 3;
    } else if (bytes.length >= 2 && bytes[0] === 0xFF && bytes[1] === 0xFE) {
      result.encoding = 'utf-16le';
      result.bom = true;
      contentStart = 2;
    } else if (bytes.length >= 2 && bytes[0] === 0xFE && bytes[1] === 0xFF) {
      result.encoding = 'utf-16be';
      result.bom = true;
      contentStart = 2;
    } else {
      result.isBinary = FileService.looksBinary(bytes);
    }

    if (!result.isBinary) {
      const decoder = util.TextDecoder.create(result.encoding);
      result.text = decoder.decodeToString(bytes.subarray(contentStart));
      result.lineEnding = FileService.detectLineEnding(result.text);
      result.trailingNewline = result.text.length > 0 &&
        (result.text.endsWith('\n') || result.text.endsWith('\r'));
    }
    return result;
  }

  private static detectLineEnding(text: string): string {
    if (text.indexOf('\r\n') >= 0) {
      return '\r\n';
    }
    if (text.indexOf('\n') >= 0) {
      return '\n';
    }
    if (text.indexOf('\r') >= 0) {
      return '\r';
    }
    return '\n';
  }

  /**
   * 将文本统一为编辑器使用的 LF 换行。
   */
  static normalizeLineEndings(text: string): string {
    if (text.indexOf('\r') < 0) {
      return text;
    }
    return text.split('\r\n').join('\n').split('\r').join('\n');
  }

  /**
   * 把编辑器中的 LF 文本转换为目标文件主要换行风格，并按原文件规则处理末尾换行。
   */
  static toFileText(normalizedText: string, lineEnding: string, trailingNewline: boolean): string {
    let text: string = FileService.normalizeLineEndings(normalizedText);
    if (lineEnding.length > 0 && lineEnding !== '\n') {
      text = text.split('\n').join(lineEnding);
    }
    if (trailingNewline && text.length > 0 && !text.endsWith(lineEnding)) {
      text += lineEnding;
    }
    return text;
  }

  /**
   * 将文本写回文件，按原编码和 BOM 输出。返回空字符串表示成功。
   * 写入前会清空目标文件；调用方应先完成内容校验。
   */
  static writeText(ref: string, text: string, encoding: string, bom: boolean): string {
    if (ref.length === 0) {
      return '目标路径为空';
    }
    let fd: number = -1;
    try {
      const encoder = new util.TextEncoder(encoding);
      const body: Uint8Array = text.length > 0 ? encoder.encodeInto(text) : new Uint8Array(0);
      const bomBytes: Uint8Array = FileService.bomBytes(encoding, bom);
      const output: Uint8Array = new Uint8Array(bomBytes.length + body.length);
      if (bomBytes.length > 0) {
        output.set(bomBytes, 0);
      }
      if (body.length > 0) {
        output.set(body, bomBytes.length);
      }

      fd = fs.openSync(ref,
        fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC).fd;
      if (output.length > 0) {
        let written: number = 0;
        while (written < output.length) {
          // offset 是文件位置，length 从缓冲区起始处计算；
          // 因此每次都要传入从 written 开始的新缓冲区，避免部分写入后重复开头数据。
          const remaining: Uint8Array = output.slice(written);
          const count: number = fs.writeSync(fd, remaining.buffer, {
            offset: written,
            length: remaining.length
          });
          if (count <= 0) {
            throw new Error('写入文件失败');
          }
          written += count;
        }
      }
      return '';
    } catch (e) {
      const error = e as BusinessError;
      return error.message.length > 0 ? error.message : '写入文件失败';
    } finally {
      if (fd >= 0) {
        try {
          fs.closeSync(fd);
        } catch (e) {
          fd = -1;
        }
      }
    }
  }

  private static bomBytes(encoding: string, bom: boolean): Uint8Array {
    if (!bom) {
      return new Uint8Array(0);
    }
    if (encoding === 'utf-16le') {
      return new Uint8Array([0xFF, 0xFE]);
    }
    if (encoding === 'utf-16be') {
      return new Uint8Array([0xFE, 0xFF]);
    }
    return new Uint8Array([0xEF, 0xBB, 0xBF]);
  }

  private static looksBinary(bytes: Uint8Array): boolean {
    const checkLength: number = Math.min(bytes.length, 64 * 1024);
    let controlBytes: number = 0;
    for (let i = 0; i < checkLength; i++) {
      const value: number = bytes[i];
      if (value === 0) {
        return true;
      }
      // 除 Tab、LF、VT、FF、CR 外的控制字符达到一定比例时按二进制处理。
      if (value < 7 || (value > 13 && value < 32)) {
        controlBytes += 1;
      }
    }
    return checkLength >= 64 && controlBytes * 10 > checkLength;
  }

  /**
   * 逐块比较两个文件的字节内容，内存占用固定。
   */
  static filesEqual(leftRef: string, rightRef: string): boolean {
    if (leftRef.length === 0 || rightRef.length === 0) {
      return false;
    }
    let leftFd: number = -1;
    let rightFd: number = -1;
    try {
      leftFd = fs.openSync(leftRef, fs.OpenMode.READ_ONLY).fd;
      rightFd = fs.openSync(rightRef, fs.OpenMode.READ_ONLY).fd;
      const leftBuffer: ArrayBuffer = new ArrayBuffer(FileService.COMPARE_CHUNK);
      const rightBuffer: ArrayBuffer = new ArrayBuffer(FileService.COMPARE_CHUNK);
      while (true) {
        const leftRead: number = fs.readSync(leftFd, leftBuffer);
        const rightRead: number = fs.readSync(rightFd, rightBuffer);
        if (leftRead !== rightRead) {
          return false;
        }
        if (leftRead === 0) {
          return true;
        }
        const leftBytes: Uint8Array = new Uint8Array(leftBuffer, 0, leftRead);
        const rightBytes: Uint8Array = new Uint8Array(rightBuffer, 0, rightRead);
        for (let i = 0; i < leftRead; i++) {
          if (leftBytes[i] !== rightBytes[i]) {
            return false;
          }
        }
      }
    } catch (e) {
      return false;
    } finally {
      if (leftFd >= 0) {
        try {
          fs.closeSync(leftFd);
        } catch (e) {
          leftFd = -1;
        }
      }
      if (rightFd >= 0) {
        try {
          fs.closeSync(rightFd);
        } catch (e) {
          rightFd = -1;
        }
      }
    }
  }

  /**
   * 历史记录里的文本内容没有原文件。为了让这类比较复用文件比较的
   * 编辑、合并和保存能力，先把文本写成应用缓存里的两个临时文件，再按文件比较。
   * 临时文件默认不写入用户目录，只有用户点击保存并选择位置时才写过去。
   */
  static diffTextsAsFiles(context: common.Context, leftText: string, rightText: string,
    leftLabel: string = '左侧文本', rightLabel: string = '右侧文本'): FileDiff {
    const dir: string = FileService.ensureScratchDir(context);
    const leftPath: string = `${dir}/left.txt`;
    const rightPath: string = `${dir}/right.txt`;
    FileService.writeScratch(leftPath, leftText, '左侧文本');
    FileService.writeScratch(rightPath, rightText, '右侧文本');

    const diff: FileDiff = FileService.diffFiles(leftPath, rightPath, leftLabel, rightLabel);
    diff.scratchLeft = true;
    diff.scratchRight = true;
    diff.leftDetail = FileService.textDetail(leftText);
    diff.rightDetail = FileService.textDetail(rightText);
    if (leftText.length === 0) {
      diff.warning = '左侧文本为空。';
    }
    if (rightText.length === 0) {
      diff.warning = diff.warning.length > 0 ? diff.warning + '\n右侧文本为空。' : '右侧文本为空。';
    }
    return diff;
  }

  /**
   * “新建空文件对比”：两侧都没有文件，也不创建任何临时文件，
   * 直接在内存里给出两个空白编辑区。保存时再由用户指定路径。
   */
  static blankDiff(): FileDiff {
    const diff = new FileDiff();
    diff.leftLabel = '未命名-左';
    diff.rightLabel = '未命名-右';
    diff.leftDetail = '未保存';
    diff.rightDetail = '未保存';
    diff.scratchLeft = true;
    diff.scratchRight = true;
    diff.blankCompare = true;
    return diff;
  }

  /**
   * 去掉“某一侧文件不存在”的警告。空白对比里没保存的一侧只是还没有文件，
   * 不该显示成文件不存在；保存后重新比较、从历史重新打开都要用同一套规则。
   */
  static stripMissingWarning(warning: string, side: number): string {
    if (warning.length === 0) {
      return warning;
    }
    const target: string = side === 0 ? '左侧文件不存在。' : '右侧文件不存在。';
    const kept: Array<string> = [];
    for (const line of warning.split('\n')) {
      if (line.length > 0 && line !== target) {
        kept.push(line);
      }
    }
    return kept.join('\n');
  }

  private static ensureScratchDir(context: common.Context): string {
    const dir: string = `${context.cacheDir}/text-compare`;
    if (!FileService.exists(dir)) {
      try {
        fs.mkdirSync(dir, true);
      } catch (e) {
        // 目录被并发创建时 mkdir 会失败，确认目录已可用就继续。
        if (!FileService.exists(dir)) {
          const error = e as BusinessError;
          const detail: string = error.message.length > 0 ? error.message : '未知错误';
          throw new Error(`创建临时文件目录失败：${detail}`);
        }
      }
    }
    return dir;
  }

  private static writeScratch(path: string, text: string, sideLabel: string): void {
    const error: string = FileService.writeText(path, text, 'utf-8', false);
    if (error.length > 0) {
      throw new Error(`${sideLabel}写入临时文件失败：${error}`);
    }
  }

  private static textDetail(text: string): string {
    const lines: number = TextDiffEngine.splitLines(text).length;
    return `${lines} 行 · ${text.length} 字符`;
  }

  /**
   * 比较两个文件并生成可直接渲染的结果。
   */
  static diffFiles(leftRef: string, rightRef: string, leftLabel: string, rightLabel: string): FileDiff {
    const diff = new FileDiff();
    diff.leftLabel = leftLabel;
    diff.rightLabel = rightLabel;
    diff.leftRef = leftRef;
    diff.rightRef = rightRef;
    diff.leftMissing = leftRef.length === 0;
    diff.rightMissing = rightRef.length === 0;

    const left: LoadedText = FileService.readText(leftRef);
    const right: LoadedText = FileService.readText(rightRef);
    diff.textTruncated = left.truncated || right.truncated;

    if (left.error.length > 0) {
      diff.message = `左侧读取失败：${left.error}`;
    }
    if (right.error.length > 0) {
      diff.message = diff.message.length > 0 ?
        `${diff.message}\n右侧读取失败：${right.error}` : `右侧读取失败：${right.error}`;
    }

    const leftDetail: string = leftRef.length === 0 ? '不存在' :
      `${Format.size(left.size)}${left.truncated ? ' · 已截断' : ''}`;
    const rightDetail: string = rightRef.length === 0 ? '不存在' :
      `${Format.size(right.size)}${right.truncated ? ' · 已截断' : ''}`;
    diff.leftDetail = leftDetail;
    diff.rightDetail = rightDetail;

    if (left.isBinary || right.isBinary) {
      diff.isBinary = true;
      diff.binaryLeftSize = Math.max(left.size, 0);
      diff.binaryRightSize = Math.max(right.size, 0);
      diff.binaryLeftRef = leftRef;
      diff.binaryRightRef = rightRef;
      // 二进制正文按需从文件读取，这里不再显示“已截断”。
      diff.leftDetail = leftRef.length === 0 ? '不存在' : Format.size(diff.binaryLeftSize);
      diff.rightDetail = rightRef.length === 0 ? '不存在' : Format.size(diff.binaryRightSize);

      if (diff.leftMissing || diff.rightMissing) {
        diff.message = '二进制文件只存在于一侧，无法进行字节级比较。';
        return diff;
      }
      if (left.error.length > 0 || right.error.length > 0) {
        diff.message = '二进制文件读取失败，无法显示字节差异。';
        return diff;
      }

      const binaryResult: BinaryDiffResult = BinaryDiffEngine.buildFromFiles(
        leftRef, rightRef, diff.binaryLeftSize, diff.binaryRightSize);
      diff.binaryRanges = binaryResult.ranges;
      diff.binaryDiffBytes = binaryResult.diffBytes;
      diff.binaryFirstDiff = binaryResult.firstDiff;
      diff.binaryRangeCount = binaryResult.rangeCount;

      if (binaryResult.error.length > 0) {
        diff.binaryRanges = [];
        diff.binaryDiffBytes = 0;
        diff.binaryFirstDiff = -1;
        diff.binaryRangeCount = 0;
        diff.message = `二进制文件比较失败：${binaryResult.error}`;
        return diff;
      }
      if (diff.binaryLeftSize === diff.binaryRightSize &&
        diff.binaryDiffBytes === 0) {
        diff.binaryEqual = true;
        diff.message = '二进制文件内容完全相同。';
        return diff;
      }

      diff.message = '二进制文件内容不同，已按文件偏移显示完整内容；每行 4 组，每组字节数可在工具栏调整。';
      if (binaryResult.rangeTruncated) {
        diff.warning = `差异区块超过 ${BinaryDiffEngine.MAX_RANGES} 个，完整内容仍会显示；` +
          `跳转和“仅差异”只覆盖前 ${BinaryDiffEngine.MAX_RANGES} 个区块。`;
      }
      return diff;
    }

    if (left.error.length > 0 || right.error.length > 0) {
      if (diff.message.length === 0) {
        diff.message = '文件读取失败。';
      }
      return diff;
    }

    const rowsResult: DiffRowsResult = TextDiffEngine.compare(left.text, right.text);
    diff.rows = rowsResult.rows;
    diff.stats = rowsResult.stats;

    if (left.truncated || right.truncated) {
      diff.warning = '文件超过 8 MB，仅比较了前 8 MB 内容。';
    }
    if (leftRef.length === 0) {
      diff.warning = diff.warning.length > 0 ? diff.warning + '\n左侧文件不存在。' : '左侧文件不存在。';
    }
    if (rightRef.length === 0) {
      diff.warning = diff.warning.length > 0 ? diff.warning + '\n右侧文件不存在。' : '右侧文件不存在。';
    }
    return diff;
  }
}

/**
 * 让出一帧，避免扫描/比较过程中界面完全卡死。
 */
export function delay(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void) => {
    setTimeout(resolve, ms);
  });
}
