import 'dart:convert';
import 'dart:isolate';
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import 'src/models.dart';

export 'src/models.dart';
export 'src/voip.dart';

/// 后台按钮回调：必须是顶层或静态函数，并加 `@pragma('vm:entry-point')`。
typedef PushBackgroundHandler = Future<void> Function(PushMessage message);

/// 远程推送、本地通知、点击跳转的统一入口：iOS 走 APNs，安卓按品牌走厂商通道、其余 FCM。
/// 通知栏消息在后台/被杀时由系统展示；本地通知由插件弹出，前台推送安卓由插件代弹、iOS 用系统横幅。
/// [init] 的 `showInForeground` 在安卓还管引擎活着时的小米透传（含后台），见 README 第 5 节。
class FlutterPushPlus {
  FlutterPushPlus._();

  static const _channel = MethodChannel('flutter_push_plus');
  static const _portName = 'flutter_push_plus.action';
  static final _local = FlutterLocalNotificationsPlugin();

  static ValueChanged<PushToken>? _onToken;
  static ValueChanged<PushMessage>? _onMessage;
  static ValueChanged<PushMessage>? _onOpen;
  static var _showInForeground = true;
  static var _webReady = false;
  static var _defaultChannel = const PushNotificationChannel('push', 'Push');
  static final _channels = <String, PushNotificationChannel>{};
  static final _categories = <String, PushCategory>{};
  static ReceivePort? _actionPort;

  /// 启动推送，须在用户同意隐私政策之后调用，App 生命周期内调一次。[onToken] 拿到/轮换令牌；
  /// [onMessage] 收到远程推送：iOS 仅前台，安卓只要引擎活着（含后台），见 README 第 5 节；
  /// [onOpen] 点了通知或按钮（远程、本地、冷启动都走这里）；[onBackgroundAction] App 被杀时点了不拉起 App 的按钮。
  static Future<void> init({
    ValueChanged<PushToken>? onToken,
    ValueChanged<PushMessage>? onMessage,
    ValueChanged<PushMessage>? onOpen,
    PushBackgroundHandler? onBackgroundAction,
    bool showInForeground = true,
    List<PushNotificationChannel> notificationChannels = const [],
    List<PushCategory> categories = const [],
  }) async {
    _onToken = onToken;
    _onMessage = onMessage;
    _onOpen = onOpen;
    _showInForeground = showInForeground;
    _categories
      ..clear()
      ..addEntries(categories.map((c) => MapEntry(c.id, c)));

    var icon = '@mipmap/ic_launcher';
    if (!kIsWeb) {
      _channel.setMethodCallHandler(_handle);
      final backgroundHandle = onBackgroundAction == null
          ? null
          : PluginUtilities.getCallbackHandle(onBackgroundAction);
      assert(
        onBackgroundAction == null || backgroundHandle != null,
        'onBackgroundAction 必须是顶层或静态函数，闭包在后台拿不到',
      );
      final native = await _channel.invokeMapMethod<String, Object?>('init', {
        'showInForeground': showInForeground,
        'backgroundHandle': backgroundHandle?.toRawHandle(),
      });
      _defaultChannel = PushNotificationChannel(
        native?['channelId'] as String? ?? _defaultChannel.id,
        native?['channelName'] as String? ?? _defaultChannel.name,
      );
      icon = native?['icon'] as String? ?? icon;
      _listenActions();
    }

    _webReady =
        await _local.initialize(
          settings: InitializationSettings(
            android: AndroidInitializationSettings(icon),
            iOS: DarwinInitializationSettings(
              requestAlertPermission: false,
              requestBadgePermission: false,
              requestSoundPermission: false,
              notificationCategories: [
                for (final c in categories)
                  DarwinNotificationCategory(
                    c.id,
                    actions: [
                      for (final a in c.actions)
                        DarwinNotificationAction.plain(
                          a.id,
                          a.title,
                          options: {
                            if (a.foreground)
                              DarwinNotificationActionOption.foreground,
                            if (a.destructive)
                              DarwinNotificationActionOption.destructive,
                          },
                        ),
                    ],
                  ),
              ],
            ),
            web: const WebInitializationSettings(),
          ),
          onDidReceiveNotificationResponse: (r) => _emit(_onOpen, _decode(r)),
          onDidReceiveBackgroundNotificationResponse: pushPlusBackgroundEntry,
        ) ??
        false;
    for (final c in [_defaultChannel, ...notificationChannels]) {
      await createNotificationChannel(c);
    }

    // 冷启动：远程推送由原生先存着，本地通知由 flutter_local_notifications 记着
    if (!kIsWeb) {
      final remote = await _channel.invokeMapMethod<String, Object?>(
        'takeLaunchOpen',
      );
      if (remote != null) _emit(_onOpen, _remote(remote));
    }
    final launch = await _local.getNotificationAppLaunchDetails();
    final response = launch?.notificationResponse;
    if ((launch?.didNotificationLaunchApp ?? false) && response != null) {
      _emit(_onOpen, _decode(response));
    }
  }

  /// 当前通道令牌；还没拿到时为 null，拿到后经 `onToken` 通知。Web 上恒为 null。
  static Future<PushToken?> getToken() async {
    if (kIsWeb) return null;
    final map = await _channel.invokeMapMethod<String, Object?>('getToken');
    return map == null ? null : _token(map);
  }

  /// 当前通知权限状态；`notDetermined` 只有 Web 能区分，移动端未授权一律是 `denied`。
  static Future<PushPermission> getPermission() async {
    if (kIsWeb) {
      return switch (_web()?.permissionStatus) {
        WebNotificationPermission.granted => PushPermission.granted,
        WebNotificationPermission.defaultPermissions =>
          PushPermission.notDetermined,
        WebNotificationPermission.denied || null => PushPermission.denied,
      };
    }
    final enabled = switch (defaultTargetPlatform) {
      TargetPlatform.iOS => (await _ios()?.checkPermissions())?.isEnabled,
      _ => await _android()?.areNotificationsEnabled(),
    };
    return (enabled ?? false) ? PushPermission.granted : PushPermission.denied;
  }

  /// 申请通知权限：iOS、安卓 13+ 弹系统授权框；Web 必须在用户点击等手势里调用。
  /// 安卓上已有权限框未关时再调会抛 `PlatformException`。
  static Future<bool> requestPermission() async {
    final granted = kIsWeb
        ? await _web()?.requestNotificationsPermission()
        : switch (defaultTargetPlatform) {
            TargetPlatform.iOS => await _ios()?.requestPermissions(
              alert: true,
              badge: true,
              sound: true,
            ),
            _ => await _android()?.requestNotificationsPermission(),
          };
    return granted ?? false;
  }

  /// 打开本 App 的系统通知设置页：用户拒绝过授权，或 ColorOS、vivo 默认关了通知时引导去开。
  static Future<void> openNotificationSettings() async {
    if (!kIsWeb) await _local.openAppNotificationSettings();
  }

  /// 弹通知，点击时 [data] 原样回到 `onOpen`（须可 JSON 序列化）。[channelId] 默认 `pushPlus.channelId`，
  /// [category] 引用 init 的按钮组；[silent] 不响不振；[ongoing]/[fullScreen] 仅安卓，[timeSensitive]/[badge] 仅 iOS。
  static Future<void> showNotification({
    required int id,
    String? title,
    String? body,
    Map<String, Object?> data = const {},
    String? channelId,
    String? category,
    bool silent = false,
    bool ongoing = false,
    bool fullScreen = false,
    bool timeSensitive = false,
    int? badge,
  }) => _show(
    id,
    PushMessage(source: PushSource.local, title: title, body: body, data: data),
    channelId: channelId,
    category: category,
    silent: silent,
    ongoing: ongoing,
    fullScreen: fullScreen,
    timeSensitive: timeSensitive,
    badge: badge,
  );

  static Future<void> cancelNotification(int id) => _local.cancel(id: id);

  static Future<void> cancelAllNotifications() => _local.cancelAll();

  static bool _isAndroid() =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  /// 安卓本机是否正在打系统电话（MODE_IN_CALL），用来给来电回忙线；非安卓为 false。
  static Future<bool> systemCallActive() async =>
      _isAndroid() &&
      await _channel.invokeMethod<bool>('systemCallActive') == true;

  /// 安卓 14 起全屏来电意图需用户放行；更低版本与非安卓视为已放行。
  static Future<bool> canUseFullScreenIntent() async =>
      !_isAndroid() ||
      await _channel.invokeMethod<bool>('canUseFullScreenIntent') != false;

  static Future<void> openFullScreenIntentSettings() async {
    if (_isAndroid()) {
      await _channel.invokeMethod<void>('openFullScreenIntentSettings');
    }
  }

  /// 安卓「显示在其他应用上层」权限（悬浮窗）；需宿主 gradle.properties 设 `pushPlus.callOverlay=true`。
  static Future<bool> canDrawOverlays() async =>
      _isAndroid() &&
      await _channel.invokeMethod<bool>('canDrawOverlays') == true;

  static Future<void> openOverlaySettings() async {
    if (_isAndroid()) await _channel.invokeMethod<void>('openOverlaySettings');
  }

  /// 安卓系统悬浮气泡（可拖动，点击拉回 App）；没有悬浮窗权限或已在画中画时不显示，再调用只更新文字。
  static Future<void> showOverlay(String text) async {
    if (_isAndroid()) {
      await _channel.invokeMethod<void>('showOverlay', {'text': text});
    }
  }

  static Future<void> hideOverlay() async {
    if (_isAndroid()) await _channel.invokeMethod<void>('hideOverlay');
  }

  /// 视频通话期间让页面退到桌面时自动进入画中画（安卓 12+，宿主 Activity 需 `supportsPictureInPicture`）；
  /// 返回系统是否支持，不支持（低版本、iOS、Web）为 false。
  static Future<bool> setPictureInPicture({
    required bool enabled,
    int width = 9,
    int height = 16,
  }) async =>
      _isAndroid() &&
      await _channel.invokeMethod<bool>('setPictureInPicture', {
            'enabled': enabled,
            'width': width,
            'height': height,
          }) ==
          true;

  /// 运行时新建安卓通知渠道（如用户关了声音，换一个静音渠道）；iOS、Web 无此概念，直接忽略。
  static Future<void> createNotificationChannel(
    PushNotificationChannel channel,
  ) async {
    _channels[channel.id] = channel;
    await _android()?.createNotificationChannel(
      AndroidNotificationChannel(
        channel.id,
        channel.name,
        importance: _importance(channel.importance),
        playSound: channel.sound,
        enableVibration: channel.vibrate,
      ),
    );
  }

  static Future<void> deleteNotificationChannel(String id) async {
    _channels.remove(id);
    await _android()?.deleteNotificationChannel(channelId: id);
  }

  static Future<void> _show(
    int id,
    PushMessage message, {
    String? channelId,
    String? category,
    bool silent = false,
    bool ongoing = false,
    bool fullScreen = false,
    bool timeSensitive = false,
    int? badge,
  }) async {
    // Web 未授权、浏览器不支持或 Service Worker 注册失败时直接不弹；刚注册还没激活的瞬间仍会抛 StateError
    if (kIsWeb &&
        (!_webReady || await getPermission() != PushPermission.granted)) {
      return;
    }
    assert(
      channelId == null || _channels.containsKey(channelId),
      '通知渠道 $channelId 未创建，先在 init(notificationChannels:) 或 createNotificationChannel 里建',
    );
    assert(
      category == null || _categories.containsKey(category),
      '按钮组 $category 未注册，先在 init(categories:) 里声明',
    );
    final channel = _channels[channelId] ?? _defaultChannel;
    await _local.show(
      id: id,
      title: message.title,
      body: message.body,
      payload: _encode(message),
      notificationDetails: NotificationDetails(
        android: AndroidNotificationDetails(
          channel.id,
          channel.name,
          importance: _importance(channel.importance),
          priority: _priority(channel.importance),
          playSound: channel.sound,
          enableVibration: channel.vibrate,
          silent: silent,
          ongoing: ongoing,
          autoCancel: !ongoing,
          fullScreenIntent: fullScreen,
          // 全屏通知按来电归类，勿扰模式下系统才会放行来电
          category: fullScreen
              ? AndroidNotificationCategory.call
              : AndroidNotificationCategory.message,
          actions: [
            for (final a
                in _categories[category]?.actions ?? const <PushAction>[])
              AndroidNotificationAction(
                a.id,
                a.title,
                showsUserInterface: a.foreground,
                cancelNotification: true,
              ),
          ],
        ),
        iOS: DarwinNotificationDetails(
          categoryIdentifier: category,
          badgeNumber: badge,
          // iOS 没有渠道，按同一个渠道的声音设置走，两端一致
          presentSound: !silent && channel.sound,
          interruptionLevel: timeSensitive
              ? InterruptionLevel.timeSensitive
              : null,
        ),
        // 同 id 原位替换时浏览器默认不再提醒，非静默要显式要求再提醒
        web: WebNotificationDetails(
          renotify: !silent,
          isSilent: silent || !channel.sound,
        ),
      ),
    );
  }

  static Future<Object?> _handle(MethodCall call) async {
    final args = (call.arguments as Map?)?.cast<String, Object?>() ?? const {};
    switch (call.method) {
      case 'token':
        _emit(_onToken, _token(args));
      case 'message':
        final message = _remote(args);
        _emit(_onMessage, message);
        // 安卓走到这里系统都不弹，有标题或正文才代弹；iOS 原生已按 showInForeground 处理
        if (_showInForeground &&
            defaultTargetPlatform == TargetPlatform.android &&
            (message.title != null || message.body != null)) {
          final channelId = args['channelId'] as String?;
          await _show(
            DateTime.now().millisecondsSinceEpoch & 0x7fffffff,
            message,
            channelId: _channels.containsKey(channelId) ? channelId : null,
          );
        }
      case 'open':
        _emit(_onOpen, _remote(args));
        // 告诉原生已处理，否则它会留给下次 takeLaunchOpen
        return true;
    }
    return null;
  }

  /// 宿主回调抛错不能打断插件流程（弹通知、init 后续步骤），也不能无声吞掉。
  static void _emit<T>(ValueChanged<T>? callback, T value) {
    try {
      callback?.call(value);
    } catch (exception, stack) {
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: exception,
          stack: stack,
          library: 'flutter_push_plus',
        ),
      );
    }
  }

  /// 不拉起 App 的按钮在后台 isolate 回调；主 isolate 活着就转回去走 onOpen。
  static void _listenActions() {
    _actionPort?.close();
    IsolateNameServer.removePortNameMapping(_portName);
    _actionPort = ReceivePort()
      ..listen((msg) {
        final [payload, actionId, reply] = msg as List;
        (reply as SendPort).send(true);
        _emit(_onOpen, _decodeJson(payload as String?, actionId as String?));
      });
    IsolateNameServer.registerPortWithName(_actionPort!.sendPort, _portName);
  }

  /// 未知环境按 null。
  static PushToken _token(Map<String, Object?> args) => PushToken(
    args['channel']! as String,
    args['token']! as String,
    environment: PushEnvironment.values.asNameMap()[args['environment']],
  );

  static PushMessage _remote(Map<String, Object?> args) => PushMessage(
    source: PushSource.remote,
    title: args['title'] as String?,
    body: args['body'] as String?,
    data: (args['data'] as Map?)?.cast<String, Object?>() ?? const {},
    actionId: args['actionId'] as String?,
  );

  static PushMessage _decode(NotificationResponse r) =>
      _decodeJson(r.payload, r.actionId);

  static String _encode(PushMessage message) => jsonEncode({
    's': message.source.name,
    't': message.title,
    'b': message.body,
    'd': message.data,
  });

  /// 不是本插件发的通知（如升级前留在通知栏的旧通知）原文放进 `data['payload']`，不能抛错。
  static PushMessage _decodeJson(String? payload, String? actionId) {
    if (payload == null || payload.isEmpty) {
      return PushMessage(source: PushSource.local, actionId: actionId);
    }
    return switch (_tryDecode(payload)) {
      {
        's': final String source,
        't': final String? title,
        'b': final String? body,
        'd': final Map<String, Object?> data,
      } =>
        PushMessage(
          source: source == PushSource.remote.name
              ? PushSource.remote
              : PushSource.local,
          title: title,
          body: body,
          data: data,
          actionId: actionId,
        ),
      _ => PushMessage(
        source: PushSource.local,
        data: {'payload': payload},
        actionId: actionId,
      ),
    };
  }

  static Object? _tryDecode(String text) {
    try {
      return jsonDecode(text);
    } on FormatException {
      return null;
    }
  }

  static Importance _importance(PushImportance i) => switch (i) {
    PushImportance.low => Importance.low,
    PushImportance.normal => Importance.defaultImportance,
    PushImportance.high => Importance.high,
    PushImportance.max => Importance.max,
  };

  static Priority _priority(PushImportance i) => switch (i) {
    PushImportance.low => Priority.low,
    PushImportance.normal => Priority.defaultPriority,
    PushImportance.high => Priority.high,
    PushImportance.max => Priority.max,
  };

  static AndroidFlutterLocalNotificationsPlugin? _android() => _local
      .resolvePlatformSpecificImplementation<
        AndroidFlutterLocalNotificationsPlugin
      >();

  static IOSFlutterLocalNotificationsPlugin? _ios() => _local
      .resolvePlatformSpecificImplementation<
        IOSFlutterLocalNotificationsPlugin
      >();

  /// 没有 Notification API 的浏览器（iOS Safari 普通标签、部分 WebView）读权限会抛错，当作不支持。
  static WebFlutterLocalNotificationsPlugin? _web() =>
      WebFlutterLocalNotificationsPlugin.isSupported
      ? _local
            .resolvePlatformSpecificImplementation<
              WebFlutterLocalNotificationsPlugin
            >()
      : null;
}

/// 插件内部使用：后台按钮的入口。主 isolate 活着就转交给 onOpen，否则调用 `onBackgroundAction`。
/// 主引擎被销毁而进程还在时端口映射不会自动删，所以要等回执，1 秒没回就当它不在。
@pragma('vm:entry-point')
Future<void> pushPlusBackgroundEntry(NotificationResponse response) async {
  final port = IsolateNameServer.lookupPortByName(FlutterPushPlus._portName);
  if (port != null) {
    final reply = ReceivePort();
    port.send([response.payload, response.actionId, reply.sendPort]);
    final alive = await reply.first.timeout(
      const Duration(seconds: 1),
      onTimeout: () => false,
    );
    reply.close();
    if (alive == true) return;
  }
  final raw = await FlutterPushPlus._channel.invokeMethod<int>(
    'getBackgroundHandle',
  );
  if (raw == null) return;
  final handler = PluginUtilities.getCallbackFromHandle(
    CallbackHandle.fromRawHandle(raw),
  );
  if (handler is PushBackgroundHandler) {
    await handler(FlutterPushPlus._decode(response));
  }
}
