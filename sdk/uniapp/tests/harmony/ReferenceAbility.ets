import { UIAbility } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { UTSHarmony } from '@uni_modules/newim-session';

export default class ReferenceAbility extends UIAbility {
  onWindowStageCreate(stage: window.WindowStage): void {
    UTSHarmony.use(this.context);
    stage.loadContent('pages/Index');
  }
}
