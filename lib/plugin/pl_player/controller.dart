import 'dart:async' show FutureRecord2, StreamSubscription, Timer, unawaited;
import 'dart:convert' show ascii;
import 'dart:math' show max;
import 'dart:ui' as ui;

import 'package:PiliPlus/http/browser_ua.dart';
import 'package:PiliPlus/http/constants.dart';
import 'package:PiliPlus/http/loading_state.dart';
import 'package:PiliPlus/http/video.dart';
import 'package:PiliPlus/models/common/account_type.dart';
import 'package:PiliPlus/models/common/video/video_type.dart';
import 'package:PiliPlus/models/user/danmaku_rule.dart';
import 'package:PiliPlus/models_new/video/video_shot/data.dart';
import 'package:PiliPlus/pages/danmaku/danmaku_model.dart';
import 'package:PiliPlus/pages/sponsor_block/block_mixin.dart';
import 'package:PiliPlus/plugin/pl_player/models/data_source.dart';
import 'package:PiliPlus/plugin/pl_player/models/data_status.dart';
import 'package:PiliPlus/plugin/pl_player/models/double_tap_type.dart';
import 'package:PiliPlus/plugin/pl_player/models/duration.dart';
import 'package:PiliPlus/plugin/pl_player/models/fullscreen_mode.dart';
import 'package:PiliPlus/plugin/pl_player/models/heart_beat_type.dart';
import 'package:PiliPlus/plugin/pl_player/models/play_repeat.dart';
import 'package:PiliPlus/plugin/pl_player/models/play_status.dart';
import 'package:PiliPlus/plugin/pl_player/models/video_fit_type.dart';
import 'package:PiliPlus/plugin/pl_player/utils/danmaku_options.dart';
import 'package:PiliPlus/plugin/pl_player/utils/fullscreen.dart';
import 'package:PiliPlus/services/audio_session.dart';
import 'package:PiliPlus/services/service_locator.dart';
import 'package:PiliPlus/services/thread_ripper/thread_ripper.dart';
import 'package:PiliPlus/utils/accounts.dart';
import 'package:PiliPlus/utils/connectivity_utils.dart';
import 'package:PiliPlus/utils/extension/box_ext.dart';
import 'package:PiliPlus/utils/feed_back.dart';
import 'package:PiliPlus/utils/ios/now_playing.dart';
import 'package:PiliPlus/utils/platform_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:PiliPlus/utils/utils.dart';
import 'package:archive/archive.dart' show getCrc32;
import 'package:canvas_danmaku/canvas_danmaku.dart';
import 'package:collection/collection.dart' show lowerBound;
import 'package:easy_debounce/easy_throttle.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform, kDebugMode;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart'
    show DeviceOrientation, HapticFeedback, MethodCall, MethodChannel;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:flutter_volume_controller/flutter_volume_controller.dart';
import 'package:get/get.dart';
import 'package:hive_ce/hive.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:native_device_orientation/native_device_orientation.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

typedef PlayCallback = Future<void>? Function();

enum PictureInPictureState { inline, requestingPiP, pipActive, restoringInline }

class PlPlayerController with BlockConfigMixin {
  Player? _videoPlayerController;
  VideoController? _videoController;

  static PlPlayerController? _instance;

  final playerStatus = PlPlayerStatus(.playing);

  final Rx<DataStatus> dataStatus = Rx(.none);

  Duration? seekToPos;
  bool hasToasted = false;
  final RxBool isSeeking = false.obs;

  final RxInt position = RxInt(0);
  final RxInt seekPosition = RxInt(0);
  int get progress => isSeeking.value ? seekPosition.value : position.value;

  int get positionInMilliseconds =>
      videoPlayerController?.state.position.inMilliseconds ?? 0;

  final RxInt buffered = RxInt(0);

  final RxInt duration = RxInt(0);

  int durationInMilliseconds = 0;

  void updateDuration(Duration value) {
    duration.value = value.inSeconds;
    durationInMilliseconds = value.inMilliseconds;
  }

  int _playerCount = 0;

  late double lastPlaybackSpeed = 1.0;
  final RxDouble _playbackSpeed = Pref.playSpeedDefault.obs;
  late final RxDouble _longPressSpeed = Pref.longPressSpeedDefault.obs;

  final RxDouble volume = RxDouble(1.0);
  final setSystemBrightness = Pref.setSystemBrightness;

  final RxDouble brightness = (-1.0).obs;

  final RxBool showControls = false.obs;

  final RxBool showPlayerInfo = false.obs;

  final RxBool showBrightnessStatus = false.obs;

  final RxBool longPressStatus = false.obs;

  final RxBool controlsLock = false.obs;

  final RxBool isFullScreen = false.obs;

  bool _isVertical = false;

  final Rx<VideoFitType> videoFit = Rx(.contain);

  bool _autoPlay = false;

  // 记录历史记录
  int? _aid;
  String? _bvid;
  int? cid;
  int? _epid;
  int? _seasonId;
  VideoType _videoType = VideoType.ugc;
  int _heartDuration = 0;
  int? width;
  int? height;

  late final tryLook = !Accounts.get(AccountType.video).isLogin && Pref.p1080;

  late DataSource dataSource;

  Timer? _timer;
  Box setting = GStorage.setting;

  // final Durations durations;

  String get bvid => _bvid!;

  /// 视频播放速度
  double get playbackSpeed => _playbackSpeed.value;

  // 长按倍速
  double get longPressSpeed => _longPressSpeed.value;

  /// [videoPlayerController] instance of Player
  Player? get videoPlayerController => _videoPlayerController;

  /// [videoController] instance of Player
  VideoController? get videoController => _videoController;

  bool isMuted = false;

  /// 镜像
  late final RxBool flipX = false.obs;

  late final RxBool flipY = false.obs;

  final RxBool isBuffering = true.obs;

  /// 全屏方向
  // ignore: unnecessary_getters_setters
  bool get isVertical => _isVertical;

  set isVertical(bool value) {
    _isVertical = value;
  }

  /// 弹幕开关
  late final RxBool enableShowDanmaku = Pref.enableShowDanmaku.obs;
  RxBool get enableShowDanmakuAdaptive => enableShowDanmaku;

  bool get isPipMode => false;
  bool isDesktopPip = false;
  static const _pictureInPictureChannel = MethodChannel(
    'com.alexmercerind/media_kit_video',
  );
  static const _pictureInPictureEventChannel = MethodChannel(
    'com.alexmercerind/media_kit_video/picture_in_picture',
  );
  PictureInPictureState _pictureInPictureTransitionState =
      PictureInPictureState.inline;
  final RxBool isRestoringPictureInPicture = false.obs;
  bool _applicationInBackground = false;
  bool _refreshVideoOnNextPlay = false;
  int _pictureInPictureSession = 0;
  String? _nowPlayingTitle;
  String? _nowPlayingArtwork;

  Map<String, Object> get _pictureInPictureState => {
    'handle': videoPlayerController!.handle.toString(),
    'session': _pictureInPictureSession,
    'loaded': dataStatus.value == .loaded,
    'completed':
        dataStatus.value == DataStatus.loaded && playerStatus.value.isCompleted,
    'position': positionInMilliseconds / 1000,
    'duration': durationInMilliseconds / 1000,
    'playing': videoPlayerController!.state.playing && playerStatus.isPlaying,
  };

  Map<String, Object> get _nowPlayingState => {
    'active': dataStatus.value == .loaded && !playerStatus.value.isCompleted,
    'title': _nowPlayingTitle ?? 'PiliPlus',
    'artwork': _nowPlayingArtwork ?? '',
    'position': positionInMilliseconds / 1000,
    'duration': durationInMilliseconds / 1000,
    'playing': videoPlayerController!.state.playing && playerStatus.isPlaying,
    'rate': playbackSpeed,
    'canSkipNext': _onSkipToNext != null,
    'canSkipPrevious': _onSkipToPrevious != null,
  };

  bool get isPictureInPictureTransitioning =>
      _pictureInPictureTransitionState != PictureInPictureState.inline;

  void setApplicationInBackground(bool value) {
    if (value &&
        defaultTargetPlatform == TargetPlatform.iOS &&
        _pictureInPictureTransitionState == PictureInPictureState.inline &&
        _videoPlayerController?.state.playing == false) {
      _refreshVideoOnNextPlay = true;
    }
    _applicationInBackground = value;
  }

  Future<void> restorePictureInPicture() async {
    try {
      await _pictureInPictureEventChannel.invokeMethod<void>(
        'PictureInPicture.Restore',
      );
    } catch (error) {
      if (kDebugMode) debugPrint('[PiP] restore failed: $error');
    }
  }

  Future<void> _handleNativePictureInPictureEvent(MethodCall call) async {
    final args = Map<Object?, Object?>.from(call.arguments as Map);
    final player = videoPlayerController;
    if (player == null ||
        args['handle'] != player.handle ||
        args['session'] != _pictureInPictureSession) {
      return;
    }

    if (call.method == 'PictureInPicture.SetPlaying') {
      if (args['playing'] == true) {
        await play();
      } else {
        await pause();
      }
      return;
    }
    if (call.method == 'PictureInPicture.Seek') {
      await seekTo(
        Duration(milliseconds: ((args['position'] as num) * 1000).round()),
      );
      return;
    }
    if (call.method != 'PictureInPicture.StateChanged') return;

    _pictureInPictureTransitionState = switch (args['state']) {
      'requestingPiP' => PictureInPictureState.requestingPiP,
      'pipActive' => PictureInPictureState.pipActive,
      'restoringInline' => PictureInPictureState.restoringInline,
      _ => PictureInPictureState.inline,
    };
    isRestoringPictureInPicture.value =
        _pictureInPictureTransitionState ==
        PictureInPictureState.restoringInline;
    _applicationInBackground = args['background'] == true;
    if (kDebugMode) {
      debugPrint('[PiP] state=${args['state']}, reason=${args['reason']}');
    }
    if (args['pauseRequired'] == true) {
      if (kDebugMode) {
        debugPrint('[PiP] pausing playback without active PiP');
      }
      await pause();
    }
  }

  Future<void> _handleNativeNowPlayingEvent(MethodCall call) async {
    switch (call.method) {
      case 'NowPlaying.Play':
        await play();
      case 'NowPlaying.Pause':
        await pause();
      case 'NowPlaying.Toggle':
        if (playerStatus.isPlaying) {
          await pause();
        } else {
          await play();
        }
      case 'NowPlaying.Seek':
        final args = Map<Object?, Object?>.from(call.arguments as Map);
        await seekTo(
          Duration(milliseconds: ((args['position'] as num) * 1000).round()),
        );
      case 'NowPlaying.Next':
        _onSkipToNext?.call();
      case 'NowPlaying.Previous':
        _onSkipToPrevious?.call();
    }
  }

  Future<void> _syncNativePictureInPicture() async {
    if (videoPlayerController == null) return;
    try {
      await _pictureInPictureChannel.invokeMapMethod<String, Object?>(
        'PictureInPicture.Update',
        _pictureInPictureState,
      );
    } catch (error, stackTrace) {
      _reportSyncFailure('Picture in Picture', error, stackTrace);
    }
    // On its own: a Picture in Picture update that fails must not keep Now
    // Playing from being told, or it stays as the last player left it
    if (videoPlayerController == null) return;
    try {
      await NativeNowPlaying.update(this, _nowPlayingState);
    } catch (error, stackTrace) {
      _reportSyncFailure('Now Playing', error, stackTrace);
    }
  }

  /// What already failed to sync: reported once, not every second.
  static final _reportedSyncFailures = <String>{};

  static void _reportSyncFailure(
    String what,
    Object error,
    StackTrace stackTrace,
  ) {
    if (kDebugMode) debugPrint('[$what] state sync failed: $error');
    if (_reportedSyncFailures.add(what)) {
      Utils.reportError('$what state sync failed: $error', stackTrace);
    }
  }

  late final RxBool isAlwaysOnTop = false.obs;
  Future<void> setAlwaysOnTop(bool value) {
    isAlwaysOnTop.value = value;
    return Future.value();
  }

  Future<void> exitDesktopPip() {
    isDesktopPip = false;
    return Future.value();
  }

  Future<void> enterDesktopPip() => Future.value();

  void toggleDesktopPip() {
    if (isDesktopPip) {
      exitDesktopPip();
    } else {
      enterDesktopPip();
    }
  }

  // 弹幕相关配置
  late final enableTapDm = PlatformUtils.isMobile && Pref.enableTapDm;
  late RuleFilter filters = Pref.danmakuFilterRule;
  // 关联弹幕控制器
  DanmakuController<DanmakuExtra>? danmakuController;
  bool showDanmaku = true;
  Set<int> dmState = <int>{};
  late final mergeDanmaku = Pref.mergeDanmaku;
  late final String midHash = getCrc32(
    ascii.encode(Accounts.main.mid.toString()),
    0,
  ).toRadixString(16);
  late final RxDouble danmakuOpacity = Pref.danmakuOpacity.obs;

  late List<double> speedList = Pref.speedList;
  late bool enableAutoLongPressSpeed = Pref.enableAutoLongPressSpeed;
  late final showControlDuration = Pref.enableLongShowControl
      ? const Duration(seconds: 30)
      : const Duration(seconds: 3);
  // 字幕
  late double subtitleFontScale = Pref.subtitleFontScale;
  late double subtitleFontScaleFS = Pref.subtitleFontScaleFS;
  late int subtitlePaddingH = Pref.subtitlePaddingH;
  int? tmpSubtitlePaddingB;
  late int subtitlePaddingB = Pref.subtitlePaddingB;
  late double subtitleBgOpacity = Pref.subtitleBgOpacity;
  final bool showVipDanmaku = Pref.showVipDanmaku; // loop unswitching
  late double subtitleStrokeWidth = Pref.subtitleStrokeWidth;
  late int subtitleFontWeight = Pref.subtitleFontWeight;

  // settings
  late final enableShrinkVideoSize = Pref.enableShrinkVideoSize;
  late final darkVideoPage = Pref.darkVideoPage;
  late final enableSlideVolumeBrightness = Pref.enableSlideVolumeBrightness;
  late final enableSlideFS = Pref.enableSlideFS;
  late final enableDragSubtitle = Pref.enableDragSubtitle;
  late final fastForBackwardDuration = Duration(
    seconds: Pref.fastForBackwardDuration,
  );

  late final preInitPlayer = Pref.preInitPlayer;
  late final showRelatedVideo = Pref.showRelatedVideo;
  late final showVideoReply = Pref.showVideoReply;
  late final reverseFromFirst = Pref.reverseFromFirst;
  late final showDmChart = Pref.showDmChart;
  late final showViewPoints = Pref.showViewPoints;
  late final showFsLockBtn = Pref.showFsLockBtn;
  late final keyboardControl = Pref.keyboardControl;
  late final uiScale = Pref.uiScale;

  late final bool autoEnterFullScreen = Pref.autoEnterFullScreen;
  late final bool autoExitFullscreen = Pref.autoExitFullscreen;
  late final bool autoPlayEnable = Pref.autoPlayEnable;
  late final bool enableVerticalExpand = Pref.enableVerticalExpand;
  late final bool pipNoDanmaku = Pref.pipNoDanmaku;

  late final bool tempPlayerConf = Pref.tempPlayerConf;

  late int? cacheVideoQa = PlatformUtils.isMobile ? null : Pref.defaultVideoQa;
  late int cacheAudioQa = Pref.defaultAudioQa;

  /// Where a quality picked in the player is saved as the default; `null`
  /// keeps it to this player's videos: with player settings for the current
  /// video only, or on Wi-Fi with 自动, which the pick would end.
  @visibleForTesting
  static String? videoQaKeyFor({
    required bool tempPlayerConf,
    required bool isWiFi,
    required bool auto,
  }) {
    if (tempPlayerConf) return null;
    if (!isWiFi) return SettingBoxKey.defaultVideoQaCellular;
    return auto ? null : SettingBoxKey.defaultVideoQa;
  }

  /// Saves [quality], picked in the player, as the default where
  /// [videoQaKeyFor] says to.
  Future<void> rememberVideoQa(int quality) async {
    if (tempPlayerConf) return;
    final key = videoQaKeyFor(
      tempPlayerConf: false,
      isWiFi: await ConnectivityUtils.isWiFi,
      auto: Pref.autoVideoQa,
    );
    if (key != null) await setting.put(key, quality);
  }

  bool enableHeart = true;
  late final String? hwdec = Pref.enableHA ? Pref.hardwareDecoding : null;

  late final progressType = Pref.btmProgressBehavior;
  late final enableQuickDouble = Pref.enableQuickDouble;
  late final fullScreenGestureReverse = Pref.fullScreenGestureReverse;

  late final isRelative = Pref.useRelativeSlide;
  late final offset = isRelative
      ? Pref.sliderDuration / 100
      : Pref.sliderDuration * 1000;

  num get sliderScale => isRelative ? durationInMilliseconds * offset : offset;

  // 播放顺序相关
  late PlayRepeat playRepeat = Pref.playRepeat;

  TextStyle get subTitleStyle => TextStyle(
    height: 1.5,
    fontSize:
        16 * (isFullScreen.value ? subtitleFontScaleFS : subtitleFontScale),
    letterSpacing: 0.1,
    wordSpacing: 0.1,
    color: Colors.white,
    fontWeight: FontWeight.values[subtitleFontWeight],
    backgroundColor: subtitleBgOpacity == 0
        ? null
        : Colors.black.withValues(alpha: subtitleBgOpacity),
  );

  late final Rx<SubtitleViewConfiguration> subtitleConfig = getSubConfig.obs;

  SubtitleViewConfiguration get getSubConfig {
    final subTitleStyle = this.subTitleStyle;
    return SubtitleViewConfiguration(
      style: subTitleStyle,
      strokeStyle: subtitleBgOpacity == 0
          ? subTitleStyle.copyWith(
              color: null,
              background: null,
              backgroundColor: null,
              foreground: Paint()
                ..color = Colors.black
                ..style = PaintingStyle.stroke
                ..strokeWidth = subtitleStrokeWidth,
            )
          : null,
      padding: EdgeInsets.only(
        left: subtitlePaddingH.toDouble(),
        right: subtitlePaddingH.toDouble(),
        bottom: subtitlePaddingB.toDouble(),
      ),
      textScaleFactor: 1,
    );
  }

  void updateSubtitleStyle() {
    subtitleConfig.value = getSubConfig;
  }

  void updateSubtitleBottomPadding(double padding) {
    tmpSubtitlePaddingB = null;
    subtitlePaddingB = padding.round().clamp(0, 200);
    updateSubtitleStyle();
  }

  void adjustSubtitlePadding() {
    if (subtitlePaddingB < 70) {
      tmpSubtitlePaddingB = subtitlePaddingB;
      subtitlePaddingB = 70;
      updateSubtitleStyle();
    }
  }

  void resetSubtitlePadding() {
    if (tmpSubtitlePaddingB case final padding?) {
      subtitlePaddingB = padding;
      tmpSubtitlePaddingB = null;
      updateSubtitleStyle();
    }
  }

  void onUpdatePadding(EdgeInsets padding) {
    updateSubtitleBottomPadding(padding.bottom);
    putSubtitleSettings();
  }

  static PlPlayerController? get instance => _instance;

  static bool instanceExists() {
    return _instance != null;
  }

  static void setPlayCallBack(
    PlayCallback? playCallBack, {
    bool Function()? onSkipToNext,
    bool Function()? onSkipToPrevious,
  }) {
    _playCallBack = playCallBack;
    _onSkipToNext = onSkipToNext;
    _onSkipToPrevious = onSkipToPrevious;
    if (playCallBack != null && _instance != null) {
      NativeNowPlaying.claim(
        _instance!,
        _instance!._handleNativeNowPlayingEvent,
      );
      unawaited(_instance!._syncNativePictureInPicture());
    }
  }

  static bool Function()? _onSkipToNext;
  static bool Function()? _onSkipToPrevious;
  static PlayCallback? _playCallBack;

  static Future<void>? playIfExists() {
    final instance = _instance;
    if (instance != null &&
        instance._applicationInBackground &&
        instance._pictureInPictureTransitionState !=
            PictureInPictureState.pipActive &&
        instance._pictureInPictureTransitionState !=
            PictureInPictureState.restoringInline) {
      return null;
    }
    return _playCallBack?.call();
  }

  // try to get PlayerStatus
  static PlayerStatus? getPlayerStatusIfExists() {
    return _instance?.playerStatus.value;
  }

  static Future<void> pauseIfExists({
    bool notify = true,
    bool isInterrupt = false,
  }) async {
    if (_instance?.playerStatus.isPlaying ?? false) {
      await _instance?.pause(notify: notify, isInterrupt: isInterrupt);
    }
  }

  static double? getVolumeIfExists() {
    return _instance?.volume.value;
  }

  static Future<void>? setVolumeIfExists(
    double volumeNew, {
    bool showIndicator = true,
  }) {
    return _instance?.setVolume(volumeNew, showIndicator: showIndicator);
  }

  Box video = GStorage.video;

  bool visible = true;

  StreamSubscription<OrientationParams>? _orientationListener;

  void _stopOrientationListener() {
    _orientationListener?.cancel();
    _orientationListener = null;
  }

  void _onOrientationChanged(OrientationParams param) {
    if (!visible || controlsLock.value) return;
    final orientation = param.orientation;
    final isFullScreen = this.isFullScreen.value;
    switch (orientation) {
      case .portraitUp:
        if (!_isVertical && isFullScreen) {
          if (!isManualFS) {
            triggerFullScreen(status: false, orientation: orientation);
          }
        } else {
          portraitUpMode();
        }
      case .portraitDown:
        return;
      case .landscapeLeft:
        if (!isFullScreen) {
          triggerFullScreen(orientation: orientation, isManualFS: false);
        } else {
          landscapeLeftMode();
        }
      case .landscapeRight:
        if (!isFullScreen) {
          triggerFullScreen(orientation: orientation, isManualFS: false);
        } else {
          landscapeRightMode();
        }
    }
  }

  // 添加一个私有构造函数
  PlPlayerController._() {
    _orientationListener = NativeDeviceOrientationPlatform.instance
        .onOrientationChanged(checkIsAutoRotate: false)
        .listen(_onOrientationChanged);

    _pictureInPictureEventChannel.setMethodCallHandler(
      _handleNativePictureInPictureEvent,
    );
    NativeNowPlaying.claim(this, _handleNativeNowPlayingEvent);
    if (!Accounts.heartbeat.isLogin || Pref.historyPause) {
      enableHeart = false;
    }
  }

  // 获取实例 传参
  static PlPlayerController getInstance() {
    // 如果实例尚未创建，则创建一个新实例
    return (_instance ??= PlPlayerController._()).._playerCount += 1;
  }

  bool _processing = false;
  bool get processing => _processing;

  // offline
  bool get isFileSource => dataSource is FileSource;

  // 初始化资源
  Future<void> setDataSource(
    DataSource dataSource, {
    bool autoplay = true,
    // 初始化播放位置
    Duration? seekTo,
    // 初始化播放速度
    double speed = 1.0,
    int? width,
    int? height,
    Duration? duration,
    // 方向
    bool? isVertical,
    // 记录历史记录
    int? aid,
    String? bvid,
    int? cid,
    int? epid,
    int? seasonId,
    VideoType? videoType,
    String? title,
    String? artwork,
    VoidCallback? onInit,
    bool autoFullScreenFlag = false,
    Future<bool> Function()? reloadMedia,
    // When the URLs were fetched, if not just now: their age counts from then
    DateTime? mediaFetchedAt,
  }) async {
    // Whoever opens the media says how to get fresh URLs for it; without
    // that, a refresh reopens the same ones
    this.reloadMedia = reloadMedia;
    try {
      _processing = true;
      showPlayerInfo.value = false;
      _videoType = videoType ?? VideoType.ugc;
      this.width = width;
      this.height = height;
      this.dataSource = dataSource;
      _autoPlay = autoplay;
      _pictureInPictureSession++;
      _nowPlayingTitle = title;
      _nowPlayingArtwork = artwork;
      // 初始化视频倍速
      // _playbackSpeed.value = speed;
      // 初始化数据加载状态
      dataStatus.value = DataStatus.loading;
      unawaited(_syncNativePictureInPicture());
      // 初始化全屏方向
      _isVertical = isVertical ?? false;
      _aid = aid;
      _bvid = bvid;
      this.cid = cid;
      _epid = epid;
      _seasonId = seasonId;

      if (showSeekPreview) {
        _clearPreview();
      }
      cancelLongPressTimer();
      if (_videoPlayerController != null &&
          _videoPlayerController!.state.playing) {
        await pause(notify: false);
      }

      if (_playerCount == 0) {
        return;
      }
      // 配置Player 音轨、字幕等等
      await _createVideoController(dataSource, seekTo);
      if (mediaFetchedAt != null && _mediaOpenedAt != null) {
        _mediaOpenedAt = mediaFetchedAt;
      }

      if (_playerCount == 0) {
        _removeListeners();
        _videoPlayerController?.dispose();
        _videoPlayerController = null;
        _videoController = null;
        return;
      }

      updateDuration(duration ?? _videoPlayerController!.state.duration);
      position.value = buffered.value = seekTo?.inSeconds ?? 0;

      dataStatus.value = .loaded;
      unawaited(_syncNativePictureInPicture());

      if (autoFullScreenFlag && autoEnterFullScreen) {
        triggerFullScreen(status: true);
      }

      await _initializePlayer();
      onInit?.call();
    } catch (err, stackTrace) {
      // Once the media is loaded, a failure in what follows (fullscreen, the
      // page's own set-up) is not a failure to load: marked as one, Now
      // Playing and Picture in Picture were told nothing plays
      if (dataStatus.value != DataStatus.loaded) {
        dataStatus.value = DataStatus.error;
      }
      Utils.reportError('plPlayer setDataSource: $err', stackTrace);
      if (kDebugMode) {
        debugPrint(stackTrace.toString());
        debugPrint('plPlayer err:  $err');
      }
    } finally {
      _processing = false;
    }
  }

  Future<Player> _initPlayer() async {
    assert(_videoPlayerController == null);
    await setupAudioSession();
    final opt = {
      'video-sync': Pref.videoSync,
      ...AudioSessionHandler.mpvOptions,
    };
    final autosync = Pref.autosync;
    if (autosync != '0') {
      opt['autosync'] = autosync;
    }

    final player = await Player.create(
      configuration: PlayerConfiguration(
        logLevel: kDebugMode ? .warn : .error,
        options: opt,
      ),
    );

    assert(_videoController == null);

    _videoController = await VideoController.create(
      player,
      configuration: VideoControllerConfiguration(
        enableHardwareAcceleration: hwdec != null,
        hwdec: hwdec,
      ),
    );

    player.setMediaHeader(userAgent: BrowserUa.pc, referer: HttpString.baseUrl);

    _startListeners(player);

    return player;
  }

  Future<Player?>? _creatingPlayer;

  /// The player, created if there is none yet; `null` when every page
  /// using it left meanwhile. Whoever asks while it is being created waits
  /// for the same one: there is never a second.
  Future<Player?> _ensurePlayer() {
    if (_videoPlayerController case final player?) return Future.value(player);
    return _creatingPlayer ??= () async {
      try {
        final player = await _initPlayer();
        if (_playerCount == 0) {
          _removeListeners();
          player.dispose();
          _videoController = null;
          return null;
        }
        return _videoPlayerController = player;
      } finally {
        _creatingPlayer = null;
      }
    }();
  }

  /// Creates the player ahead of the media: it takes a while, and what to
  /// play is often still being asked for.
  void warmUpPlayer() {
    if (_playerCount == 0) return;
    // A failure shows when the media is opened
    _ensurePlayer().then((_) {}, onError: (_) {});
    unawaited(threadRipper.prepare());
  }

  // 配置播放器
  Future<void> _createVideoController(
    DataSource dataSource,
    Duration? seekTo,
  ) async {
    isBuffering.value = false;
    _heartDuration = 0;
    danmakuController?.clear();

    final player = await _ensurePlayer();
    if (player == null) return;

    final Map<String, String> extras = {};

    if (dataSource is FileSource) {
      extras['cache'] = 'no';
    } else {
      extras.addAll(
        Pref.initBuffer(_playbackSpeed.value, await ConnectivityUtils.isWiFi),
      );
    }

    var video = dataSource.videoSource;
    var audio = dataSource.audioSource;
    if (dataSource is NetworkSource) {
      // Both at once: each may wait for the proxy's server
      (video, audio) = await (
        threadRipper.wrap(video),
        audio != null && audio.isNotEmpty
            ? threadRipper.wrap(audio, audio: true)
            : Future<String?>.value(audio),
      ).wait;
    }
    if (audio != null && audio.isNotEmpty) {
      extras['audio-files'] = '"${audio.replaceAll(':', r'\:')}"';
    }

    await player.open(
      Media(video, start: seekTo, extras: extras.isEmpty ? null : extras),
      play: false,
    );
    _mediaOpenedAt = dataSource is NetworkSource ? DateTime.now() : null;
  }

  /// Fetches fresh URLs for what plays and reopens the player with them;
  /// `false` when it could not.
  Future<bool> Function()? reloadMedia;

  /// When the network media now open was opened.
  DateTime? _mediaOpenedAt;

  /// Signed media URLs stop working after a while (hours, long before the
  /// `deadline` they carry): older ones are fetched afresh on a refresh.
  static const _mediaUrlMaxAge = Duration(minutes: 30);

  @visibleForTesting
  static bool shouldFetchFreshUrls({
    required bool openFailed,
    required Duration? age,
  }) => openFailed || (age != null && age > _mediaUrlMaxAge);

  /// Reopens the media at the current position: with fresh URLs when
  /// opening failed ([openFailed]) or the URLs may have expired, else with
  /// the same ones.
  Future<void>? refreshPlayer({bool openFailed = false}) {
    if (dataSource is FileSource) {
      return null;
    }
    final reload = reloadMedia;
    final openedAt = _mediaOpenedAt;
    if (reload != null &&
        shouldFetchFreshUrls(
          openFailed: openFailed,
          age: openedAt == null ? null : DateTime.now().difference(openedAt),
        )) {
      return reload().then((reloaded) {
        if (!reloaded) return _reopenMedia();
      });
    }
    return _reopenMedia();
  }

  Future<void>? _reopenMedia() {
    if (_videoPlayerController case final ctr? when (ctr.current.isNotEmpty)) {
      return ctr.open(
        ctr.current.last.copyWith(start: ctr.state.position),
        play: true,
      );
    }
    return null;
  }

  // 开始播放
  Future<void> _initializePlayer() async {
    if (_instance == null) return;
    // 设置倍速
    if (_videoPlayerController?.state.rate != _playbackSpeed.value) {
      await setPlaybackSpeed(_playbackSpeed.value);
    }
    _initVideoFit();
    // if (_looping) {
    //   await setLooping(_looping);
    // }

    // 跳转播放
    // if (seekTo != Duration.zero) {
    //   await this.seekTo(seekTo);
    // }

    // 自动播放
    if (_autoPlay) {
      playIfExists();
      // await play(duration: duration);
    }
  }

  List<StreamSubscription>? _subscriptions;
  final Set<ValueChanged<Duration>> _positionListeners = {};
  final Set<ValueChanged<PlayerStatus>> _statusListeners = {};

  /// 播放事件监听
  void _startListeners(NativePlayer player) {
    assert(_subscriptions == null);
    threadRipper.playbackAhead = () => _playbackAhead(player);
    final stream = player.stream;
    _subscriptions = [
      /// playing
      stream.playing.listen((bool playing) {
        WakelockPlus.toggle(enable: playing);
        if (playing) {
          playerStatus.value = .playing;
        } else {
          playerStatus.value = .paused;
        }

        for (final element in _statusListeners) {
          element(playing ? .playing : .paused);
        }

        final seconds = videoPlayerController!.state.position.inSeconds;
        unawaited(_syncNativePictureInPicture());
        if (seconds != 0) {
          makeHeartBeat(seconds, type: .status);
        }
      }),

      ///completed
      stream.completed.listen((bool completed) {
        if (completed) {
          playerStatus.value = .completed;

          for (final element in _statusListeners) {
            element(.completed);
          }

          makeHeartBeat(-1, type: .completed);
          unawaited(_syncNativePictureInPicture());
        }
      }),

      /// position
      stream.position.listen((Duration position) {
        final posInSeconds = position.inSeconds;

        if (posInSeconds != this.position.value) {
          this.position.value = posInSeconds;

          makeHeartBeat(posInSeconds);
          // Every second, Now Playing included: told less often, iOS showed
          // nothing for the app
          unawaited(_syncNativePictureInPicture());
        }

        for (final element in _positionListeners) {
          element(position);
        }
      }),
      stream.duration.listen((value) {
        updateDuration(value);
        unawaited(_syncNativePictureInPicture());
      }),
      stream.buffer.listen((Duration buffer) {
        buffered.value = buffer.inSeconds;
      }),
      stream.buffering.listen((bool buffering) {
        isBuffering.value = buffering;
      }),
      if (kDebugMode)
        stream.log.listen(((PlayerLog log) {
          if (log.level == 'error' || log.level == 'fatal') {
            Utils.reportError('${log.level}: ${log.prefix}: ${log.text}', null);
          } else {
            debugPrint(log.toString());
          }
        })),
      stream.error.listen((String event) {
        if (dataSource is FileSource &&
            event.startsWith("Failed to open file")) {
          return;
        }
        // http too: the multi-CDN proxy's URLs
        if (event.startsWith("Failed to open http") ||
            event.startsWith("Can not open external file http") ||
            //tcp: ffurl_read returned 0xdfb9b0bb
            //tcp: ffurl_read returned 0xffffff99
            event.startsWith('tcp: ffurl_read returned ')) {
          EasyThrottle.throttle(
            'controllerStream.error.listen',
            const Duration(milliseconds: 10000),
            () {
              Future.delayed(const Duration(milliseconds: 3000), () {
                // if (kDebugMode) {
                //   debugPrint("isBuffering.value: ${isBuffering.value}");
                // }
                // if (kDebugMode) {
                //   debugPrint("_buffered.value: ${_buffered.value}");
                // }
                if (isBuffering.value && buffered.value == 0) {
                  SmartDialog.showToast(
                    '视频链接打开失败，重试中',
                    displayTime: const Duration(milliseconds: 500),
                  );
                  // Most likely the signed URL expired: fetch fresh ones
                  refreshPlayer(openFailed: true);
                }
              });
            },
          );
        } else if (event.startsWith('Could not open codec')) {
          SmartDialog.showToast('无法加载解码器, $event，可能会切换至软解');
        } else {
          if (event.startsWith("error running") ||
              event.startsWith("Failed to open .") ||
              event.startsWith("Cannot open") ||
              event.startsWith("Can not open")) {
            return;
          }
          if (dataSource is NetworkSource &&
              (event.startsWith('tls:') ||
                  event.startsWith('http:') ||
                  event.startsWith('Seek failed'))) {
            final video = threadRipper.describeRoute(
              player.getProperty('path'),
            );
            final audio = threadRipper.describeRoute(
              player.getProperty('current-tracks/audio/external-filename'),
            );
            Utils.reportError(
              '$event\nvideo=${video.isEmpty ? "unknown" : video}, '
              'audio=${audio.isEmpty ? "unknown" : audio}, '
              'position=${position.value}s, buffered=${buffered.value}s',
            );
          } else {
            Utils.reportError(event);
          }
          // SmartDialog.showToast('视频加载错误, $event');
        }
      }),
    ];
  }

  /// Seconds of playback buffered ahead, at the current speed; `null` while
  /// the player waits for data, or has nothing ahead.
  static double? _playbackAhead(NativePlayer player) {
    final state = player.state;
    if (state.buffering) return null;
    final ahead = state.buffer - state.position;
    if (ahead <= Duration.zero) return null;
    return ahead.inMilliseconds / 1000 / (state.rate > 0 ? state.rate : 1);
  }

  /// 移除事件监听
  void _removeListeners() {
    threadRipper.playbackAhead = null;
    _subscriptions?.forEach((e) => e.cancel());
    _subscriptions?.clear();
    _subscriptions = null;
  }

  /// 跳转至指定位置
  Future<void> seekTo(Duration position) async {
    if (_playerCount == 0) return;

    _heartDuration = position.inSeconds;

    danmakuController?.clear();
    try {
      await _videoPlayerController?.seek(position);
    } catch (e) {
      if (kDebugMode) debugPrint('seek failed: $e');
    }
  }

  /// 设置倍速
  Future<void> setPlaybackSpeed(double speed) async {
    lastPlaybackSpeed = playbackSpeed;

    if (speed == _videoPlayerController?.state.rate) {
      return;
    }

    _videoPlayerController?.setProperty(
      'video-sync',
      speed > 2 ? 'audio' : Pref.videoSync,
    );
    _videoPlayerController?.setProperty('speed', speed.toString());
    if (_videoPlayerController != null) {
      _videoPlayerController!.state.rate = speed;
    }
    _playbackSpeed.value = speed;
    if (danmakuController != null) {
      try {
        DanmakuOption updatedOption = danmakuController!.option.copyWith(
          duration: DanmakuOptions.danmakuDuration / speed,
          staticDuration: DanmakuOptions.danmakuStaticDuration / speed,
        );
        danmakuController!.updateOption(updatedOption);
      } catch (_) {}
    }
  }

  /// 播放视频
  Future<void> play({bool repeat = false, bool hideControls = true}) async {
    if (_playerCount == 0) return;
    // 播放时自动隐藏控制条
    controls = !hideControls;
    // repeat为true，将从头播放
    if (repeat) {
      // await seekTo(Duration.zero);
      await seekTo(Duration.zero);
    }

    await audioSessionHandler?.setActive(true);
    final refreshVideo = _refreshVideoOnNextPlay;
    _refreshVideoOnNextPlay = false;
    final player = _videoPlayerController;
    if (refreshVideo && player != null && dataSource is! FileSource) {
      await player.command(const ['set', 'hwdec', 'no']);
      final openedAt = _mediaOpenedAt;
      final Future<void>? refresh =
          shouldFetchFreshUrls(
            openFailed: false,
            age: openedAt == null ? null : DateTime.now().difference(openedAt),
          )
          // The URLs may have expired while away: the media is opened anew
          ? refreshPlayer()
          : null;
      if (refresh != null) {
        await refresh;
      } else {
        // The video output did not survive the background, the media did:
        // the decoder and output are set up again on the same stream, and
        // what is buffered stays
        await _reinitVideo(player);
        await player.play();
      }
      if (hwdec != null) {
        await player.command(['set', 'hwdec', hwdec!]);
      }
    } else {
      await player?.play();
    }

    playerStatus.value = PlayerStatus.playing;
    // screenManager.setOverlays(false);
  }

  /// Takes the video track off and puts it back: mpv sets up its decoder
  /// and output again, and goes on from the demuxer's cache.
  Future<void> _reinitVideo(Player player) async {
    final vid = player.getProperty('vid');
    await player.command(const ['set', 'vid', 'no']);
    await player.command([
      'set',
      'vid',
      vid.isEmpty || vid == 'no' ? 'auto' : vid,
    ]);
  }

  /// 暂停播放
  Future<void> pause({bool notify = true, bool isInterrupt = false}) async {
    await _videoPlayerController?.pause();
    playerStatus.value = PlayerStatus.paused;

    // 主动暂停时让出音频焦点
    if (!isInterrupt) {
      await audioSessionHandler?.setActive(false);
    }
  }

  bool tripling = false;

  /// 隐藏控制条
  void hideTaskControls() {
    _timer?.cancel();
    _timer = Timer(showControlDuration, () {
      if (!isSeeking.value && !tripling) {
        controls = false;
      }
      _timer = null;
    });
  }

  void onSeekStart(int seekFrom) {
    seekPosition.value = seekFrom;
    isSeeking.value = true;
  }

  void onSeekEnd() {
    if (showSeekPreview) {
      showPreview.value = false;
    }
    hasToasted = false;
    isSeeking.value = false;
    hideTaskControls();
  }

  final RxBool volumeIndicator = false.obs;
  Timer? volumeTimer;
  bool volumeInterceptEventStream = false;

  /// mpv stays at full volume and the system volume does the lowering, so
  /// the sound is never lowered twice. mpv only drops to 0 while muted.
  Future<void> syncPlayerMute() =>
      _videoPlayerController?.setVolume(isMuted ? 0 : 100) ??
      Future<void>.value();

  Future<void> setVolume(double volume, {bool showIndicator = true}) async {
    if (this.volume.value != volume) {
      this.volume.value = volume;
      try {
        FlutterVolumeController.updateShowSystemUI(false);
        await FlutterVolumeController.setVolume(volume);
      } catch (err) {
        if (kDebugMode) debugPrint(err.toString());
      }
    }
    if (showIndicator) {
      volumeIndicator.value = true;
    }
    volumeInterceptEventStream = true;
    volumeTimer?.cancel();
    volumeTimer = Timer(const Duration(milliseconds: 200), () {
      volumeIndicator.value = false;
      volumeInterceptEventStream = false;
    });
  }

  /// Toggle Change the videofit accordingly
  void toggleVideoFit(VideoFitType value) {
    _prefFit = videoFit.value = value;
    video.put(VideoBoxKey.cacheVideoFit, value.index);
  }

  /// 读取fit
  var _prefFit = VideoFitType.values[Pref.cacheVideoFit];
  void _initVideoFit() {
    if (_prefFit == .fill && _isVertical) {
      videoFit.value = .contain;
    } else {
      videoFit.value = _prefFit;
    }
  }

  set controls(bool visible) {
    showControls.value = visible;
    _timer?.cancel();
    if (visible) {
      hideTaskControls();
    }
  }

  Timer? longPressTimer;
  void cancelLongPressTimer() {
    longPressTimer?.cancel();
    longPressTimer = null;
  }

  /// 设置长按倍速状态
  Future<void> setLongPressStatus(bool val) async {
    if (controlsLock.value) {
      return;
    }
    if (longPressStatus.value == val) {
      return;
    }
    if (val) {
      if (playerStatus.isPlaying) {
        longPressStatus.value = val;
        HapticFeedback.lightImpact();
        await setPlaybackSpeed(
          enableAutoLongPressSpeed ? playbackSpeed * 2 : longPressSpeed,
        );
      }
    } else {
      // if (kDebugMode) debugPrint('$playbackSpeed');
      longPressStatus.value = val;
      await setPlaybackSpeed(lastPlaybackSpeed);
    }
  }

  bool get isCompleted =>
      videoPlayerController!.state.completed ||
      durationInMilliseconds - positionInMilliseconds <= 50;

  // 双击播放、暂停
  Future<void> onDoubleTapCenter() async {
    final player = videoPlayerController!;
    if (isCompleted) {
      await player.seek(Duration.zero);
      await play();
    } else if (player.state.playing) {
      await pause();
    } else {
      await play();
    }
  }

  final RxBool mountSeekBackwardButton = false.obs;
  final RxBool mountSeekForwardButton = false.obs;

  void onDoubleTapSeekBackward() {
    mountSeekBackwardButton.value = true;
  }

  void onDoubleTapSeekForward() {
    mountSeekForwardButton.value = true;
  }

  void onForward(Duration duration) {
    onForwardBackward(videoPlayerController!.state.position + duration);
  }

  void onBackward(Duration duration) {
    onForwardBackward(videoPlayerController!.state.position - duration);
  }

  void onForwardBackward(Duration duration) {
    seekTo(
      duration.clamp(Duration.zero, videoPlayerController!.state.duration),
    ).whenComplete(play);
  }

  void doubleTapFuc(DoubleTapType type) {
    if (!enableQuickDouble) {
      onDoubleTapCenter();
      return;
    }
    switch (type) {
      case DoubleTapType.left:
        // 双击左边区域 👈
        onDoubleTapSeekBackward();
        break;
      case DoubleTapType.center:
        onDoubleTapCenter();
        break;
      case DoubleTapType.right:
        // 双击右边区域 👈
        onDoubleTapSeekForward();
        break;
    }
  }

  /// 关闭控制栏
  void onLockControl(bool val) {
    feedBack();
    controlsLock.value = val;
    if (!val && showControls.value) {
      showControls.refresh();
    }
    controls = !val;
  }

  void _setFullScreen(bool val) {
    isFullScreen.value = val;
    updateSubtitleStyle();
  }

  double screenRatio = 0.0;
  bool isManualFS = true;
  late final FullScreenMode mode = Pref.fullScreenMode;
  late final removeSafeArea = Pref.removeSafeArea;

  Future<void>? changeOrientation({
    required bool isVertical,
    DeviceOrientation? orientation,
  }) {
    if (orientation == null && (mode == .none || mode == .gravity)) {
      return null;
    }
    if (orientation == null &&
        (mode == .vertical ||
            (mode == .auto && isVertical) ||
            (mode == .ratio && (isVertical || screenRatio < kScreenRatio)))) {
      return portraitUpMode();
    } else {
      // https://github.com/flutter/flutter/issues/73651
      // https://github.com/flutter/flutter/issues/183708
      if (orientation == .landscapeLeft) {
        return landscapeLeftMode();
      } else {
        return landscapeRightMode();
      }
    }
  }

  // 全屏
  bool _fsProcessing = false;
  Future<void> triggerFullScreen({
    bool status = true,
    bool inAppFullScreen = false,
    DeviceOrientation? orientation,
    bool isManualFS = true,
  }) async {
    if (isDesktopPip) return;
    if (isFullScreen.value == status) return;

    if (_fsProcessing) return;
    _fsProcessing = true;
    this.isManualFS = isManualFS;
    try {
      if (status) {
        if (PlatformUtils.isMobile) {
          hideSystemBar();
          await changeOrientation(
            isVertical: isVertical,
            orientation: orientation,
          );
        } else {
          await enterDesktopFullScreen(inAppFullScreen: inAppFullScreen);
        }
      } else {
        if (PlatformUtils.isMobile) {
          if (!removeSafeArea) {
            showSystemBar();
          }
          if (orientation == null && mode == .none) {
            return;
          }
          await resetScreenRotation();
        } else {
          await exitDesktopFullScreen();
        }
      }
    } finally {
      _setFullScreen(status);
      _fsProcessing = false;
    }
  }

  void addPositionListener(ValueChanged<Duration> listener) {
    if (_playerCount == 0) return;
    _positionListeners.add(listener);
  }

  void removePositionListener(ValueChanged<Duration> listener) =>
      _positionListeners.remove(listener);

  void addStatusLister(ValueChanged<PlayerStatus> listener) {
    if (_playerCount == 0) return;
    _statusListeners.add(listener);
  }

  void removeStatusLister(ValueChanged<PlayerStatus> listener) =>
      _statusListeners.remove(listener);

  // 记录播放记录
  Future<void>? makeHeartBeat(
    int progress, {
    HeartBeatType type = .playing,
    bool isManual = false,
    dynamic aid,
    dynamic bvid,
    dynamic cid,
    dynamic epid,
    dynamic seasonId,
    VideoType? videoType,
  }) {
    if (!enableHeart || progress == 0 || (playerStatus.isPaused && !isManual)) {
      return null;
    }

    Future<void> send() {
      return VideoHttp.heartBeat(
        aid: aid ?? _aid,
        bvid: bvid ?? _bvid,
        cid: cid ?? this.cid,
        progress: progress,
        epid: epid ?? _epid,
        seasonId: seasonId ?? _seasonId,
        videoType: videoType ?? _videoType,
      );
    }

    switch (type) {
      case .playing:
        if (progress - _heartDuration >= 5) {
          _heartDuration = progress;
          return send();
        }
      case .status:
        if (progress - _heartDuration >= 2) {
          _heartDuration = progress;
          return send();
        }
      case .completed:
        if (playerStatus.isCompleted &&
            (durationInMilliseconds - positionInMilliseconds) <= 1000) {
          progress = -1;
        }
        return send();
    }
    return null;
  }

  void setPlayRepeat(PlayRepeat type) {
    playRepeat = type;
    if (!tempPlayerConf) video.put(VideoBoxKey.playRepeat, type.index);
  }

  void putSubtitleSettings() {
    setting.putAllNE({
      SettingBoxKey.subtitleFontScale: subtitleFontScale,
      SettingBoxKey.subtitleFontScaleFS: subtitleFontScaleFS,
      SettingBoxKey.subtitlePaddingH: subtitlePaddingH,
      SettingBoxKey.subtitlePaddingB: tmpSubtitlePaddingB ?? subtitlePaddingB,
      SettingBoxKey.subtitleBgOpacity: subtitleBgOpacity,
      SettingBoxKey.subtitleStrokeWidth: subtitleStrokeWidth,
      SettingBoxKey.subtitleFontWeight: subtitleFontWeight,
    });
  }

  bool _isCloseAll = false;
  bool get isCloseAll => _isCloseAll;

  Future<void>? resetScreenRotation() => portraitUpMode();

  void onCloseAll() {
    _isCloseAll = true;
    dispose();
    Get.until((route) => route.isFirst);
  }

  void dispose() {
    // 每次减1，最后销毁
    resetScreenRotation();
    cancelLongPressTimer();
    if (!_isCloseAll && _playerCount > 1) {
      _playerCount -= 1;
      _heartDuration = 0;
      return;
    }

    _playerCount = 0;
    if (removeSafeArea) {
      showSystemBar();
    }
    danmakuController = null;
    _stopOrientationListener();
    setPlayCallBack(null);
    dmState.clear();
    if (showSeekPreview) {
      _clearPreview();
    }
    _timer?.cancel();
    // _position.close();
    // _playerEventSubs?.cancel();
    // _sliderPosition.close();
    // _sliderTempPosition.close();
    // _isSliderMoving.close();
    // _duration.close();
    // _buffered.close();
    // _showControls.close();
    // _controlsLock.close();

    // playerStatus.close();
    // dataStatus.close();

    _removeListeners();
    _positionListeners.clear();
    _statusListeners.clear();
    if (playerStatus.isPlaying) {
      WakelockPlus.disable();
    }
    if (kDebugMode) {
      debugPrint('dispose player');
    }
    _pictureInPictureEventChannel.setMethodCallHandler(null);
    unawaited(NativeNowPlaying.release(this));
    if (_videoPlayerController case final player?) {
      unawaited(
        player.dispose().then((_) => audioSessionHandler?.deactivate()),
      );
    }
    _videoPlayerController = null;
    _videoController = null;
    _instance = null;
  }

  static void updatePlayCount() {
    if (_instance?._playerCount == 1) {
      _instance?.dispose();
    } else {
      _instance?._playerCount -= 1;
    }
  }

  late final Map<String, ui.Image?> previewCache = {};
  LoadingState<VideoShotData>? videoShot;
  late final RxBool showPreview = false.obs;
  late final showSeekPreview = Pref.showSeekPreview;
  late final previewIndex = RxnInt();

  void updatePreviewIndex(int seconds) {
    if (videoShot == null) {
      videoShot = LoadingState.loading();
      getVideoShot();
      return;
    }
    if (videoShot case Success(:final response)) {
      showPreview.value = true;
      previewIndex.value = max(0, lowerBound(response.index, seconds + 1) - 2);
    }
  }

  void _clearPreview() {
    showPreview.value = false;
    previewIndex.value = null;
    videoShot = null;
    for (final i in previewCache.values) {
      i?.dispose();
    }
    previewCache.clear();
  }

  Future<void> getVideoShot() async {
    videoShot = await VideoHttp.videoshot(bvid: bvid, cid: cid!);
  }

  void onPopInvokedWithResult(bool didPop, Object? result) {
    if (didPop) {
      if (playerStatus.isPlaying) {
        pause();
      }

      setPlayCallBack(null);

      return;
    }

    if (controlsLock.value) {
      onLockControl(false);
      return;
    }
    if (isDesktopPip) {
      exitDesktopPip();
      return;
    }
    if (isFullScreen.value) {
      triggerFullScreen(status: false);
      return;
    }
    Get.back();
  }
}
