import { common } from '@kit.AbilityKit';

export class UTSHarmony {
  private static context?: common.UIAbilityContext;

  static use(context: common.UIAbilityContext): void {
    UTSHarmony.context = context;
  }

  static getUIAbilityContext(): common.UIAbilityContext {
    if (!UTSHarmony.context) {
      throw new Error('UIAbility is unavailable');
    }
    return UTSHarmony.context;
  }
}
