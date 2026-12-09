import { FileDiff } from './DiffModels';

/** 工作标签的类型：文件差异对比、文件比较入口、目录比较入口。 */
export enum TabKind {
  Diff = 0,
  File = 1,
  Directory = 2
}

/**
 * 顶部标签栏里的一个工作标签。
 * 用 @Observed 让标签栏订阅 dirty 变化、让目录宿主订阅重放 / 刷新参数变化；
 * 当前是否激活由 Index 按 activeKey 计算后下发。
 */
@Observed
export class DiffTab {
  key: string = '';
  kind: TabKind = TabKind.Diff;
  title: string = '';
  /** kind === Diff 时的差异会话。 */
  diff: FileDiff = new FileDiff();
  /** 打开这个标签时所处的位置（view-0 历史或某个文件 / 目录比较标签的 key）。 */
  origin: string = 'view-0';
  dirty: boolean = false;
  /** kind === Directory：从历史打开时的重放参数与刷新令牌。 */
  replayLeftUri: string = '';
  replayRightUri: string = '';
  replayLeftName: string = '';
  replayRightName: string = '';
  replayToken: number = 0;
  refreshToken: number = 0;
}
