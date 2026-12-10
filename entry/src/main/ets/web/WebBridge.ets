import { Logger } from '../common/Logger';

/**
 * 暴露给前端 JS 的原生桥。
 * 前端通过 window.TVShellNative.log('...') 调用，日志会进入 hilog。
 */
export class NativeBridge {
  log(message: string): void {
    Logger.info(`[web] ${message}`);
  }

  getVersion(): string {
    return '1.0.0';
  }

  getPlatform(): string {
    return 'harmonyos';
  }
}
