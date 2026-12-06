import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { AppTheme } from '../common/Theme';
import { FileDiff } from '../model/DiffModels';
import { FileService, PickerService, SelectedItem, delay } from '../core/FileService';
import { HistoryService } from '../core/HistoryService';

/**
 * 两个文件的比较入口。
 */
@Component
export struct FileComparePanel {
  @State leftUri: string = '';
  @State leftName: string = '';
  @State leftDetail: string = '';
  @State rightUri: string = '';
  @State rightName: string = '';
  @State rightDetail: string = '';
  @State busy: boolean = false;
  @State comparing: boolean = false;
  @State errorText: string = '';

  onCompared: (diff: FileDiff) => void = () => {};

  private async chooseLeft(): Promise<void> {
    await this.choose(true);
  }

  private async chooseRight(): Promise<void> {
    await this.choose(false);
  }

  private async choose(left: boolean): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    this.errorText = '';
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const item: SelectedItem | undefined = await PickerService.pickFile(context);
      if (item !== undefined) {
        if (left) {
          this.leftUri = item.uri;
          this.leftName = item.name;
          this.leftDetail = item.sizeText;
        } else {
          this.rightUri = item.uri;
          this.rightName = item.name;
          this.rightDetail = item.sizeText;
        }
      }
    } catch (e) {
      const error = e as BusinessError;
      if (!this.isCanceled(error)) {
        this.errorText = `选择文件失败：${error.message}`;
      }
    } finally {
      this.busy = false;
    }
  }

  private isCanceled(error: BusinessError): boolean {
    return error.code === 13900042 || error.code === 16000003;
  }

  private swap(): void {
    const leftUri: string = this.leftUri;
    const leftName: string = this.leftName;
    const leftDetail: string = this.leftDetail;
    this.leftUri = this.rightUri;
    this.leftName = this.rightName;
    this.leftDetail = this.rightDetail;
    this.rightUri = leftUri;
    this.rightName = leftName;
    this.rightDetail = leftDetail;
  }

  private async compare(): Promise<void> {
    if (this.leftUri.length === 0 || this.rightUri.length === 0 || this.comparing) {
      return;
    }
    this.comparing = true;
    this.errorText = '';
    await delay(30);
    try {
      const diff: FileDiff = FileService.diffFiles(this.leftUri, this.rightUri,
        this.leftName, this.rightName);
      HistoryService.addFile(diff, this.leftUri, this.rightUri);
      this.comparing = false;
      this.onCompared(diff);
    } catch (e) {
      const error = e as BusinessError;
      this.errorText = `比较失败：${error.message}`;
      this.comparing = false;
    }
  }

  build() {
    Scroll() {
      Column({ space: 16 }) {
        this.hero()
        if (this.errorText.length > 0) {
          this.errorBanner()
        }
        Row({ space: 10 }) {
          this.fileCard(true)
          this.fileCard(false)
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        this.actions()
        this.tips()
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 18, bottom: 28 })
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .height('100%')
    .scrollBar(BarState.Off)
  }

  @Builder
  hero() {
    Row({ space: 14 }) {
      Text('⇄')
        .fontSize(28)
        .fontColor('#FFFFFF')
        .width(58)
        .height(58)
        .textAlign(TextAlign.Center)
        .borderRadius(16)
        .linearGradient({
          angle: 135,
          colors: [['#0E639C', 0.0], ['#007ACC', 1.0]]
        })
      Column({ space: 4 }) {
        Text('文件比较')
          .fontSize(19)
          .fontWeight(FontWeight.Bold)
          .fontColor(AppTheme.text)
        Text('选择两个文件，逐行、逐词高亮差异')
          .fontSize(12)
          .fontColor(AppTheme.textDim)
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
  }

  @Builder
  fileCard(left: boolean) {
    Column({ space: 10 }) {
      Row({ space: 8 }) {
        Text(left ? 'A' : 'B')
          .fontSize(12)
          .fontWeight(FontWeight.Bold)
          .fontColor(left ? '#FFFFFF' : AppTheme.text)
          .width(24)
          .height(24)
          .textAlign(TextAlign.Center)
          .borderRadius(6)
          .backgroundColor(left ? AppTheme.accent : AppTheme.bgHover)
        Text(left ? '左侧文件' : '右侧文件')
          .fontSize(11)
          .fontColor(AppTheme.textDim)
        Blank()
        Text('选择')
          .fontSize(11)
          .fontColor(AppTheme.accent)
      }
      .width('100%')

      Blank()

      Text(left ?
        (this.leftName.length > 0 ? this.leftName : '点击选择文件') :
        (this.rightName.length > 0 ? this.rightName : '点击选择文件'))
        .fontSize(14)
        .fontWeight(FontWeight.Medium)
        .fontColor(left ?
          (this.leftName.length > 0 ? AppTheme.text : AppTheme.textFaint) :
          (this.rightName.length > 0 ? AppTheme.text : AppTheme.textFaint))
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')

      Text(left ?
        (this.leftDetail.length > 0 ? this.leftDetail : '支持文本与二进制文件') :
        (this.rightDetail.length > 0 ? this.rightDetail : '支持文本与二进制文件'))
        .fontSize(10)
        .fontColor(AppTheme.textFaint)
        .maxLines(1)
        .width('100%')
    }
    .layoutWeight(1)
    .height(146)
    .padding(14)
    .backgroundColor(AppTheme.bgElevated)
    .borderRadius(12)
    .border({
      width: 1,
      color: left ?
        (this.leftName.length > 0 ? AppTheme.accentDim : AppTheme.border) :
        (this.rightName.length > 0 ? AppTheme.accentDim : AppTheme.border)
    })
    .onClick(() => {
      if (left) {
        this.chooseLeft();
      } else {
        this.chooseRight();
      }
    })
  }

  @Builder
  actions() {
    Row({ space: 10 }) {
      Button(this.comparing ? '正在比较…' : '开始比较')
        .layoutWeight(1)
        .height(44)
        .fontSize(14)
        .fontColor('#FFFFFF')
        .backgroundColor(this.leftUri.length > 0 && this.rightUri.length > 0 && !this.busy ?
          AppTheme.accent : AppTheme.bgHover)
        .enabled(this.leftUri.length > 0 && this.rightUri.length > 0 && !this.busy && !this.comparing)
        .borderRadius(9)
        .onClick(() => {
          this.compare();
        })
      Button('交换')
        .width(78)
        .height(44)
        .fontSize(13)
        .fontColor(AppTheme.text)
        .backgroundColor(AppTheme.bgPanel)
        .borderRadius(9)
        .onClick(() => {
          this.swap();
        })
    }
    .width('100%')
  }

  @Builder
  tips() {
    Column({ space: 8 }) {
      Text('使用说明')
        .fontSize(11)
        .fontWeight(FontWeight.Medium)
        .fontColor(AppTheme.textDim)
      this.tipRow('并排 / 统一两种视图，适合不同屏幕宽度')
      this.tipRow('行背景表示新增、删除或修改，行内高亮到具体词')
      this.tipRow('可开启“仅差异”隐藏无关内容，使用“上一处/下一处”快速跳转')
      this.tipRow('并排视图两侧都可直接编辑，行号和差异高亮会保留')
      this.tipRow('同步和编辑只修改内存内容，点击“保存”或按 Ctrl+S 才写回文件')
      this.tipRow('二进制文件自动识别，并给出内容是否相同的结论')
    }
    .width('100%')
    .padding(14)
    .backgroundColor(AppTheme.bgElevated)
    .borderRadius(12)
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  tipRow(text: string) {
    Row({ space: 8 }) {
      Text('·')
        .fontSize(14)
        .fontColor(AppTheme.accent)
      Text(text)
        .fontSize(11)
        .fontColor(AppTheme.textDim)
        .layoutWeight(1)
    }
    .width('100%')
    .alignItems(VerticalAlign.Top)
  }

  @Builder
  errorBanner() {
    Row({ space: 8 }) {
      Text('!')
        .fontSize(11)
        .fontWeight(FontWeight.Bold)
        .fontColor(AppTheme.removedText)
        .width(18)
        .height(18)
        .textAlign(TextAlign.Center)
        .borderRadius(9)
        .backgroundColor(AppTheme.removedBg)
      Text(this.errorText)
        .fontSize(11)
        .fontColor(AppTheme.removedText)
        .layoutWeight(1)
    }
    .width('100%')
    .padding(10)
    .backgroundColor(AppTheme.removedBg)
    .borderRadius(8)
  }
}
