import { worker, MessageEvents } from '@kit.ArkTS';
import { referencePush, WorkerCommand } from '../ReferencePush';

@Entry
@Component
struct Index {
  @State status: string = '正在检查 SDK';
  @State pushStatus: string = '';
  @State pushConfigured: boolean = false;
  @StorageLink('newimForeground') @Watch('resumeSession') foreground: boolean = false;
  private sdkWorker: worker.ThreadWorker | undefined;
  private stopPush?: () => void;

  aboutToAppear(): void {
    const context = this.getUIContext().getHostContext();
    if (!context) {
      this.status = '应用存储不可用';
      return;
    }
    this.startCheck(context.filesDir);
  }

  private startCheck(filesDir: string): void {
    try {
      const sdk = new worker.ThreadWorker('entry/ets/workers/SdkWorker.ets');
      this.sdkWorker = sdk;
      sdk.onmessage = (event: MessageEvents): void => {
        if (this.sdkWorker === sdk) {
          this.showResult(event.data as string);
        }
      };
      sdk.onerror = (): void => {
        if (this.sdkWorker === sdk) {
          this.status = 'SDK 工作线程出错';
        }
      };
      this.send('open', filesDir);
      this.stopPush = referencePush.listen(command => {
        if (this.sdkWorker === sdk) {
          sdk.postMessage(command);
        }
      });
    } catch {
      this.stopCheck();
      this.status = '无法启动 SDK 检查';
    }
  }

  aboutToDisappear(): void {
    this.stopCheck();
  }

  private resumeSession(): void {
    if (this.foreground) {
      try {
        this.send('resume');
      } catch {
        this.status = 'SDK 工作线程无法恢复';
      }
    }
  }

  private stopCheck(): void {
    this.stopPush?.();
    this.stopPush = undefined;
    const sdk = this.sdkWorker;
    this.sdkWorker = undefined;
    try {
      const close: WorkerCommand = { kind: 'close' };
      sdk?.postMessage(close);
    } catch {
      try {
        sdk?.terminate();
      } catch {
        this.status = 'SDK 工作线程关闭失败';
      }
    }
  }

  private send(kind: string, value?: string): void {
    const command: WorkerCommand = { kind: kind, value: value };
    this.sdkWorker?.postMessage(command);
  }

  private showResult(result: string): void {
    switch (result) {
      case 'ready': this.status = '共享 SDK 可用'; break;
      case 'failed': this.status = 'SDK 检查失败'; break;
      case 'push_configured': this.pushConfigured = true; break;
      case 'push_registered': this.pushStatus = '离线通知已登记'; break;
      case 'push_unregistered': this.pushStatus = '离线通知已关闭'; break;
      case 'push_registration_retry': this.pushStatus = '正在重试通知登记'; break;
      case 'push_registration_rejected': this.pushStatus = '通知登记授权已失效'; break;
      case 'push_cleanup_unconfirmed': this.pushStatus = '尚未确认通知退订'; break;
    }
  }

  build() {
    Column({ space: 12 }) {
      Text('NewIM')
        .fontSize(24)
      Text(this.status)
      if (this.pushConfigured) {
        Text(this.pushStatus)
        Button('开启离线通知').onClick(() => this.send('push_enable'))
        Button('关闭离线通知').onClick(() => this.send('push_disable'))
      }
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
  }
}
