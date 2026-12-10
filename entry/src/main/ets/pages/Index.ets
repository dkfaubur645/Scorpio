import { webview } from '@kit.ArkWeb';
import { inputMethod } from '@kit.IMEKit';
import { common, bundleManager } from '@kit.AbilityKit';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { window } from '@kit.ArkUI';
import { picker } from '@kit.CoreFileKit';
import { Logger } from '../common/Logger';
import { LocalProxyServer, ImportSummary } from '../net/LocalProxyServer';
import { NativeBridge } from '../web/WebBridge';

/** 与 Android 壳一致的“再按一次返回退出”时间窗。 */
const BACK_EXIT_WINDOW_MS: number = 2000;

/**
 * 与 Android 壳一致的返回键脚本：
 * 优先交给前端 __pandaHandleBack，其次回退 hash 路由，最后返回 exit。
 */
const BACK_SCRIPT: string =
  "(function(){try{if(typeof window.__pandaHandleBack==='function'){var r=window.__pandaHandleBack();" +
    "if(r==='handled'||r==='back'||r==='exit')return r;}" +
    "var h=location.hash||'';if(h&&h!=='#/'&&h!=='#'){history.back();return 'back';}return 'exit';}catch(e){return 'exit';}})()";

/**
 * 软键盘附加失败后的补救脚本：重新聚焦当前输入框，让 ArkWeb 再向系统申请一次软键盘。
 * 只切换焦点，不清空已输入内容，并尽量恢复光标位置。
 */
const IME_RETRY_SCRIPT: string =
  "(function(){var a=document.activeElement;if(!a)return 'none';" +
    "var t=(a.tagName||'').toUpperCase();" +
    "if(t!=='INPUT'&&t!=='TEXTAREA'&&a.isContentEditable!==true)return 'none';" +
    "var s=null,e=null;try{s=a.selectionStart;e=a.selectionEnd;}catch(x){}" +
    "a.blur();setTimeout(function(){try{a.focus();" +
    "if(s!==null&&s!==undefined){try{a.setSelectionRange(s,e);}catch(x){}}}catch(x){}},80);" +
    "return 'retry';})()";

@Entry
@Component
struct Index {
  private controller: webview.WebviewController = new webview.WebviewController();
  private bridge: NativeBridge = new NativeBridge();
  private fullScreenHandler: FullScreenExitHandler | null = null;
  private abilityContext: common.UIAbilityContext | null = null;
  private mainWindow: window.Window | null = null;
  private lastBackAt: number = 0;
  private backInFlight: boolean = false;
  private imeRetryCount: number = 0;
  private imeRetryPending: boolean = false;
  private imeLastFailAt: number = 0;
  private imeListenerReady: boolean = false;

  @State pageUrl: string = '';
  @State bootError: string = '';
  @State isFullScreen: boolean = false;

  aboutToAppear(): void {
    const ctx: common.UIAbilityContext | undefined =
      this.getUIContext().getHostContext() as common.UIAbilityContext | undefined;
    if (ctx === undefined) {
      this.bootError = '无法获取应用上下文';
      return;
    }
    this.abilityContext = ctx;
    this.applyEdgeToEdge();
    this.registerImeRecovery();
    if (this.isPhone()) {
      this.applyOrientation('portrait');
    }

    const server: LocalProxyServer = LocalProxyServer.get();
    server.setNativeActionHandler((name: string, payload: string): Promise<string> => {
      return this.handleNativeAction(name, payload);
    });
    server.start((path: string): Promise<ArrayBuffer | null> => this.readAsset(path),
      `${ctx.filesDir}/panda-storage`, this.versionName())
      .then((port: number): void => {
        this.pageUrl = `http://127.0.0.1:${port}/`;
        Logger.info(`page url: ${this.pageUrl}`);
      })
      .catch((err: BusinessError): void => {
        this.bootError = `本地服务启动失败: ${err.message}`;
        Logger.error(this.bootError);
      });
  }

  aboutToDisappear(): void {
    if (this.imeListenerReady) {
      try {
        inputMethod.offAttachmentDidFail();
      } catch (e) {
        Logger.warn(`off ime attach listener failed: ${(e as BusinessError).message}`);
      }
      this.imeListenerReady = false;
    }
    if (this.mainWindow !== null) {
      try {
        this.mainWindow.off('avoidAreaChange');
      } catch (e) {
        Logger.warn(`off avoidAreaChange failed: ${(e as BusinessError).message}`);
      }
    }
    LocalProxyServer.get().stop().catch((err: BusinessError): void => {
      Logger.warn(`stop proxy failed: ${err.message}`);
    });
  }

  onBackPress(): boolean {
    // 网页全屏时先退出全屏，与 Android customView 的处理一致。
    if (this.isFullScreen) {
      this.lastBackAt = 0;
      this.exitFullScreen();
      return true;
    }
    if (this.backInFlight) {
      return true;
    }
    if (this.pageUrl.length === 0) {
      this.confirmBackExit();
      return true;
    }
    this.backInFlight = true;
    try {
      this.controller.runJavaScript(BACK_SCRIPT).then((value: string): void => {
        this.backInFlight = false;
        this.handleBackResult(value);
      }).catch((err: BusinessError): void => {
        this.backInFlight = false;
        Logger.warn(`back script failed: ${err.message}`);
        this.confirmBackExit();
      });
    } catch (e) {
      this.backInFlight = false;
      Logger.warn(`back script failed: ${(e as BusinessError).message}`);
      this.confirmBackExit();
    }
    return true;
  }

  private handleBackResult(value: string): void {
    const raw: string = value === undefined || value === null ? '' : value.trim();
    let result: string = raw;
    if (result.length >= 2 && result.startsWith('"') && result.endsWith('"')) {
      result = result.substring(1, result.length - 1);
    }
    if (result === 'handled' || result === 'back') {
      this.lastBackAt = 0;
      return;
    }
    this.confirmBackExit();
  }

  private confirmBackExit(): void {
    const now: number = Date.now();
    if (this.lastBackAt > 0 && now - this.lastBackAt <= BACK_EXIT_WINDOW_MS) {
      this.lastBackAt = 0;
      if (this.abilityContext !== null) {
        this.abilityContext.terminateSelf().catch((err: BusinessError): void => {
          Logger.warn(`terminate failed: ${err.message}`);
        });
      }
      return;
    }
    this.lastBackAt = now;
    try {
      this.getUIContext().getPromptAction().showToast({
        message: '再按一次返回退出',
        duration: 1500
      });
    } catch (e) {
      Logger.warn(`toast failed: ${(e as BusinessError).message}`);
    }
  }

  private versionName(): string {
    try {
      const info: bundleManager.BundleInfo =
        bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      return info.versionName;
    } catch (e) {
      Logger.warn(`version read failed: ${(e as BusinessError).message}`);
    }
    return '1.0.0';
  }

  private readAsset(path: string): Promise<ArrayBuffer | null> {
    const ctx: common.UIAbilityContext | undefined = this.abilityContext ?? undefined;
    if (ctx === undefined) {
      return Promise.resolve<ArrayBuffer | null>(null);
    }
    return ctx.resourceManager.getRawFileContent(path)
      .then((data: Uint8Array): ArrayBuffer | null => {
        // Uint8Array 可能是共享 buffer 的视图（byteOffset != 0），必须按视图范围拷贝。
        return data.buffer.slice(data.byteOffset, data.byteOffset + data.byteLength);
      })
      .catch((): ArrayBuffer | null => null);
  }

  private async handleNativeAction(name: string, payload: string): Promise<string> {
    Logger.info(`native action: ${name} ${payload}`);
    let obj: Record<string, Object> = {};
    try {
      obj = JSON.parse(payload) as Record<string, Object>;
    } catch (e) {
      obj = {};
    }
    if (name === 'import-subscription') {
      // 订阅导入已停用：线路弹窗只保留「导入 JSON 文件」。
      throw new Error('订阅导入已停用');
    }
    if (name === 'import-file') {
      const summary: ImportSummary = await this.pickImportFile();
      return JSON.stringify(summary);
    }
    if (name === 'fullscreen') {
      const enabled: boolean = obj['enabled'] === true;
      this.applyWindowFullScreen(enabled);
      return '';
    }
    if (name === 'orientation') {
      const mode: string = obj['mode'] !== undefined ? obj['mode'] as string : '';
      this.applyOrientation(mode);
      return '';
    }
    if (name === 'open-url') {
      const target: string = obj['url'] !== undefined ? obj['url'] as string : '';
      const lower: string = target.toLowerCase();
      // 与 Android 壳一致：只接受 http(s)，避免打开任意 scheme。
      if (lower.startsWith('http://') || lower.startsWith('https://')) {
        this.openExternal(target);
      }
    }
    return '';
  }

  private async pickImportFile(): Promise<ImportSummary> {
    const ctx: common.UIAbilityContext | null = this.abilityContext;
    if (ctx === null) {
      throw new Error('无法获取应用上下文');
    }
    const documentPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker(ctx);
    const options: picker.DocumentSelectOptions = new picker.DocumentSelectOptions();
    options.maxSelectNumber = 1;
    options.fileSuffixFilters = ['.json'];
    const uris: Array<string> = await documentPicker.select(options);
    if (uris.length === 0) {
      throw new Error('已取消');
    }
    return await LocalProxyServer.get().importSourcesFromUri(uris[0]);
  }

  /** 与 Android 壳一致：只有手机强制方向，平板跟随系统。 */
  private isPhone(): boolean {
    return deviceInfo.deviceType === 'phone';
  }

  private applyOrientation(mode: string): void {
    if (!this.isPhone() || this.abilityContext === null) {
      return;
    }
    window.getLastWindow(this.abilityContext).then((win: window.Window) => {
      if (mode === 'landscape') {
        win.setPreferredOrientation(window.Orientation.AUTO_ROTATION_LANDSCAPE);
      } else if (mode === 'portrait') {
        win.setPreferredOrientation(window.Orientation.PORTRAIT);
      } else {
        win.setPreferredOrientation(window.Orientation.UNSPECIFIED);
      }
    }).catch((err: BusinessError): void => {
      Logger.warn(`orientation failed: ${err.message}`);
    });
  }

  /** 应用启动即进入沉浸式，交给注入的安全区变量控制内容留白。 */
  private applyEdgeToEdge(): void {
    if (this.abilityContext === null) {
      return;
    }
    window.getLastWindow(this.abilityContext).then((win: window.Window) => {
      this.mainWindow = win;
      win.setWindowLayoutFullScreen(true).catch((err: BusinessError): void => {
        Logger.warn(`layout fullscreen failed: ${err.code} ${err.message}`);
      });
      const props: window.SystemBarProperties = {
        statusBarColor: '#00000000',
        navigationBarColor: '#00000000',
        statusBarContentColor: '#FFFFFF',
        navigationBarContentColor: '#FFFFFF'
      };
      win.setWindowSystemBarProperties(props).catch((err: BusinessError): void => {
        Logger.warn(`system bar style failed: ${err.code} ${err.message}`);
      });
      try {
        win.on('avoidAreaChange', (): void => {
          this.injectSafeArea();
        });
      } catch (e) {
        Logger.warn(`on avoidAreaChange failed: ${(e as BusinessError).message}`);
      }
      this.injectSafeArea();
    }).catch((err: BusinessError): void => {
      Logger.warn(`edge-to-edge failed: ${err.message}`);
    });
  }

  /**
   * 把系统栏 / 刘海尺寸写入前端使用的 CSS 变量。
   * Web 的 CSS px 等于 vp，因此需要把窗口返回的物理 px 换算成 vp。
   */
  private injectSafeArea(): void {
    if (this.mainWindow === null || this.pageUrl.length === 0) {
      return;
    }
    try {
      const system: window.AvoidArea =
        this.mainWindow.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
      const cutout: window.AvoidArea =
        this.mainWindow.getWindowAvoidArea(window.AvoidAreaType.TYPE_CUTOUT);
      const topPx: number = Math.max(system.visible ? system.topRect.height : 0,
        cutout.visible ? cutout.topRect.height : 0);
      const bottomPx: number = Math.max(system.visible ? system.bottomRect.height : 0,
        cutout.visible ? cutout.bottomRect.height : 0);
      const leftPx: number = Math.max(system.visible ? system.leftRect.width : 0,
        cutout.visible ? cutout.leftRect.width : 0);
      const rightPx: number = Math.max(system.visible ? system.rightRect.width : 0,
        cutout.visible ? cutout.rightRect.width : 0);
      const sat: number = this.getUIContext().px2vp(topPx);
      const sab: number = this.getUIContext().px2vp(bottomPx);
      const sal: number = this.getUIContext().px2vp(leftPx);
      const sar: number = this.getUIContext().px2vp(rightPx);
      const script: string = '(function(){var d=document.documentElement;if(!d)return;' +
        `d.style.setProperty('--android-sat','${sat.toFixed(1)}px');` +
        `d.style.setProperty('--android-sab','${sab.toFixed(1)}px');` +
        `d.style.setProperty('--android-sal','${sal.toFixed(1)}px');` +
        `d.style.setProperty('--android-sar','${sar.toFixed(1)}px');})()`;
      this.controller.runJavaScript(script).catch((err: BusinessError): void => {
        Logger.warn(`inject safe area failed: ${err.message}`);
      });
    } catch (e) {
      Logger.warn(`safe area read failed: ${(e as BusinessError).message}`);
    }
  }

  /**
   * 订阅“输入法附加失败”事件。
   * 系统输入法冷启动可能超过 ArkWeb 的 1.5s 附加超时（模拟器、低端设备或首次拉起时常见），
   * 表现为软键盘弹出后立刻收起。收到失败后重新聚焦输入框，让 ArkWeb 再申请一次。
   */
  private registerImeRecovery(): void {
    if (deviceInfo.sdkApiVersion < 22) {
      Logger.info('ime recovery unavailable on this api level');
      return;
    }
    try {
      inputMethod.onAttachmentDidFail((): void => {
        this.onImeAttachFailed();
      });
      this.imeListenerReady = true;
    } catch (e) {
      Logger.warn(`ime attach listener failed: ${(e as BusinessError).message}`);
    }
  }

  private onImeAttachFailed(): void {
    const now: number = Date.now();
    // 间隔超过 15s 说明是新的输入场景，重置重试次数。
    if (now - this.imeLastFailAt > 15000) {
      this.imeRetryCount = 0;
    }
    this.imeLastFailAt = now;
    if (this.imeRetryPending || this.imeRetryCount >= 5) {
      return;
    }
    this.imeRetryPending = true;
    this.imeRetryCount++;
    const attempt: number = this.imeRetryCount;
    Logger.warn(`ime attach failed, retry ${attempt}`);
    // 系统输入法冷启动期间 IMSA 会立刻返回失败，等它真正起来之后再申请。
    setTimeout((): void => {
      this.imeRetryPending = false;
      this.controller.runJavaScript(IME_RETRY_SCRIPT).then((value: string): void => {
        Logger.info(`ime retry ${attempt} result: ${value}`);
      }).catch((err: BusinessError): void => {
        Logger.warn(`ime retry script failed: ${err.message}`);
      });
    }, 2200);
  }

  private applyWindowFullScreen(enable: boolean): void {
    const win: window.Window | null = this.mainWindow;
    if (win === null) {
      return;
    }
    if (enable) {
      const hide: Array<'status' | 'navigation'> = [];
      win.setWindowSystemBarEnable(hide).catch((err: BusinessError): void => {
        Logger.warn(`hide bars failed: ${err.message}`);
      });
      win.setWindowKeepScreenOn(true).catch((err: BusinessError): void => {
        Logger.warn(`keep screen on failed: ${err.message}`);
      });
    } else {
      const show: Array<'status' | 'navigation'> = ['status', 'navigation'];
      win.setWindowSystemBarEnable(show).catch((err: BusinessError): void => {
        Logger.warn(`show bars failed: ${err.message}`);
      });
      win.setWindowKeepScreenOn(false).catch((err: BusinessError): void => {
        Logger.warn(`keep screen off failed: ${err.message}`);
      });
    }
    // 系统栏显隐后避让区尺寸会变化，延迟重新注入。
    setTimeout((): void => {
      this.injectSafeArea();
    }, 150);
  }

  private exitFullScreen(): void {
    this.isFullScreen = false;
    if (this.fullScreenHandler !== null) {
      try {
        this.fullScreenHandler.exitFullScreen();
      } catch (e) {
        Logger.warn(`exitFullScreen failed: ${(e as BusinessError).message}`);
      }
      this.fullScreenHandler = null;
    }
    this.applyWindowFullScreen(false);
  }

  private isInternalUrl(target: string): boolean {
    const lower: string = target.toLowerCase();
    if (lower.startsWith('about:') || lower.startsWith('blob:') || lower.startsWith('data:') ||
      lower.startsWith('file:')) {
      return true;
    }
    if (this.pageUrl.length > 0 && lower.startsWith(this.pageUrl.toLowerCase())) {
      return true;
    }
    return lower.startsWith('http://127.0.0.1:') || lower.startsWith('http://localhost:');
  }

  private openExternal(target: string): void {
    if (this.abilityContext === null) {
      return;
    }
    this.abilityContext.startAbility({
      action: 'ohos.want.action.viewData',
      entities: ['entity.system.browsable'],
      uri: target
    }).catch((err: BusinessError): void => {
      Logger.warn(`open url failed: ${err.message}`);
    });
  }

  build() {
    Stack() {
      if (this.pageUrl.length > 0) {
        Web({ src: this.pageUrl, controller: this.controller })
          .javaScriptAccess(true)
          .domStorageAccess(true)
          .databaseAccess(true)
          .fileAccess(true)
          .imageAccess(true)
          .onlineImageAccess(true)
          .mediaPlayGestureAccess(false)
          .mixedMode(MixedMode.All)
          .cacheMode(CacheMode.Default)
          .darkMode(WebDarkMode.Auto)
          .zoomAccess(false)
          // 软键盘不改变 Web 视口：ArkWeb 在 RESIZE_CONTENT 下重排会把输入框焦点打断，
          // 表现为键盘弹出后立刻收起。改为浮层模式，由网页自行处理遮挡。
          .keyboardAvoidMode(WebKeyboardAvoidMode.OVERLAYS_CONTENT)
          .horizontalScrollBarAccess(false)
          .verticalScrollBarAccess(false)
          .javaScriptProxy({
            object: this.bridge,
            name: 'TVShellNative',
            methodList: ['log', 'getVersion', 'getPlatform'],
            controller: this.controller
          })
          .onConsole((event: OnConsoleEvent) => {
            Logger.info(`[console] ${event.message.getMessage()}`);
            return false;
          })
          .onErrorReceive((event: OnErrorReceiveEvent) => {
            Logger.error(`[web] ${event.error.getErrorCode()} ${event.error.getErrorInfo()}`);
          })
          .onLoadIntercept((event: OnLoadInterceptEvent) => {
            // 只处理主框架跳转；外链交给系统浏览器，避免替换掉 App 界面。
            if (!event.data.isMainFrame()) {
              return false;
            }
            const target: string = event.data.getRequestUrl();
            if (this.isInternalUrl(target)) {
              return false;
            }
            if (target.toLowerCase().startsWith('http://') || target.toLowerCase().startsWith('https://')) {
              this.openExternal(target);
              return true;
            }
            return false;
          })
          .onPageEnd((event: OnPageEndEvent) => {
            Logger.info(`[web] page end: ${event.url}`);
            this.imeRetryCount = 0;
            this.imeRetryPending = false;
            this.imeLastFailAt = 0;
            this.injectSafeArea();
          })
          .onFullScreenEnter((event: FullScreenEnterEvent) => {
            Logger.info('web enter fullscreen');
            this.fullScreenHandler = event.handler;
            this.isFullScreen = true;
            this.applyWindowFullScreen(true);
          })
          .onFullScreenExit(() => {
            Logger.info('web exit fullscreen');
            this.isFullScreen = false;
            this.fullScreenHandler = null;
            this.applyWindowFullScreen(false);
          })
          .width('100%')
          .height('100%')
      } else {
        Column({ space: 12 }) {
          if (this.bootError.length > 0) {
            Text(this.bootError)
              .fontSize(15)
              .fontColor('#FF7A7A')
              .textAlign(TextAlign.Center)
              .padding(24)
          } else {
            LoadingProgress()
              .width(48)
              .height(48)
              .color('#E8C07D')
            Text('正在启动本地服务…')
              .fontSize(14)
              .fontColor('#9AA4B2')
          }
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
      }

      if (this.isFullScreen) {
        Row() {
          Text('退出全屏')
            .fontSize(13)
            .fontColor('#FFFFFF')
            .padding({ left: 14, right: 14, top: 7, bottom: 7 })
            .backgroundColor('#99000000')
            .borderRadius(16)
            .onClick(() => {
              this.exitFullScreen();
            })
        }
        .position({ x: 14, y: 14 })
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#0E0D0B')
  }
}
