import { closeSession, configureHarmony, invokeSession, openSession } from '@uni_modules/newim-session';

@Entry
@Component
struct Index {
  @State status: string = '检查会话适配';
  private session?: string;

  aboutToAppear(): void {
    const context = this.getUIContext().getHostContext();
    if (!context || !configureHarmony(context.filesDir + '/newim-test-ca.pem', false)) {
      return;
    }
    this.session = openSession('https://127.0.0.1', 'newim_probe', (session, type) => {
      if (session === this.session) {
        this.status = type;
      }
    });
    invokeSession(this.session, 'listPending', '{"limit":1}', code => {
      if (code) {
        this.status = code;
      }
    });
  }

  aboutToDisappear(): void {
    if (this.session) {
      closeSession(this.session);
    }
  }

  build() {
    Text(this.status)
  }
}
