// Copyright 2025 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// What, if anything, outranks the user's own (Base layer) value of a setting right now.
typedef NS_ENUM(NSInteger, DOLConfigOverride) {
  /// The user's own value is in effect.
  DOLConfigOverrideNone = 0,
  /// Set for this run by the app: the adaptive clock or an explicit runtime override (CurrentRun),
  /// or by netplay, a movie or the command line.
  DOLConfigOverrideAuto,
  /// Set by the running game's settings (GlobalGame / LocalGame INI).
  DOLConfigOverrideGame,
};

/// Typed config bridge for Graphics settings (safe for Swift)
@interface DOLConfigBridge : NSObject

// Backend
+ (NSString*)gfxBackend;
+ (void)setGfxBackend:(NSString*)value;

// VSync
+ (BOOL)gfxVSync;
+ (void)setGfxVSync:(BOOL)enabled;

// Aspect ratio (underlying enum rawValue)
+ (NSInteger)gfxAspectRatio;
+ (void)setGfxAspectRatio:(NSInteger)value;

// Graphics > Settings
// Internal Resolution (EFB Scale)
// Returns the configured EFB scale integer (see Config::GFX_EFB_SCALE)
// Caller is responsible for mapping to display labels.
// Also see Config::GFX_MAX_EFB_SCALE for bounds if needed.
+ (NSInteger)gfxEfbScale;
// The user's own EFB scale: the Base layer, ignoring game and explicit runtime overrides.
// Settings screens show and seed from this, so the value a MANUAL setter writes back is never an
// auto one.
+ (NSInteger)gfxEfbScaleBase;
// MANUAL setter — writes Base (resolver step #3 layer discipline).
+ (void)setGfxEfbScale:(NSInteger)scale;
// Badge helpers: which layer above Base, if any, decides the key now. Settings screens show the
// user's Base value, so while this is not None they disable the control and badge it ("Auto" or
// "Game"): an edit there would not apply until the override goes away. The clock helpers cover both
// the clock and its enable key (a game INI may set either).
+ (DOLConfigOverride)efbScaleOverride;
+ (DOLConfigOverride)overclockOverride;
+ (DOLConfigOverride)viOverclockOverride;
+ (NSSet<NSString*>*)overriddenTuningFlags NS_SWIFT_NAME(overriddenTuningFlags());
// Tests only: stand in for a running game's LocalGame INI (a layer with no file behind it) that
// sets the EFB scale and enables the CPU overclock, and take it away again. Outside emulation
// there is no game layer, so these never touch a real game's settings.
+ (void)addTestGameLayerWithEfbScale:(NSInteger)scale;
+ (void)removeTestGameLayer;
/// Tests only: the same stand-in layer, holding the audio volume. Remove with removeTestGameLayer.
+ (void)addTestGameLayerWithAudioVolume:(NSInteger)percent;
/// Tests only: seed the CurrentRun copies a running game can leave, and end that run.
+ (void)setMainEmulationSpeedCurrentRunForTesting:(NSInteger)percent;
+ (void)setAudioMuteOnDisabledSpeedLimitCurrentRunForTesting:(BOOL)enabled;
+ (void)endRunForTesting;
// Maximum Internal Resolution supported by backend/device
+ (NSInteger)gfxEfbMaxScale;
// GPU Texture Decoding
+ (BOOL)gfxEnableGPUTextureDecoding;
+ (void)setGfxEnableGPUTextureDecoding:(BOOL)enabled;
// Widescreen Hack (boolean)
+ (BOOL)gfxWidescreenHack;
+ (void)setGfxWidescreenHack:(BOOL)enabled;
// Disable Fog (boolean)
+ (BOOL)gfxDisableFog;
+ (void)setGfxDisableFog:(BOOL)enabled;

// Async present
+ (BOOL)gfxAsyncPresent;
+ (void)setGfxAsyncPresent:(BOOL)enabled;

// Shader compilation
+ (NSInteger)gfxShaderCompilationMode;
+ (void)setGfxShaderCompilationMode:(NSInteger)mode;
+ (BOOL)gfxWaitForShadersBeforeStarting;
+ (void)setGfxWaitForShadersBeforeStarting:(BOOL)enabled;
+ (BOOL)gfxEFBPrewarm;
+ (void)setGfxEFBPrewarm:(BOOL)enabled;

// Controllers (single page)
+ (BOOL)mainBackgroundInput;
+ (void)setMainBackgroundInput:(BOOL)enabled;
+ (BOOL)connectWiimotesForControllerInterface;
+ (void)setConnectWiimotesForControllerInterface:(BOOL)enabled;

// Debug
+ (BOOL)mainFastmem;
+ (void)setMainFastmem:(BOOL)enabled;
+ (BOOL)mainSyncOnSkipIdle;
+ (void)setMainSyncOnSkipIdle:(BOOL)enabled;

// Idle loop detection / fast-forward toggles
+ (BOOL)mainRelaxedIdleDetection;
+ (void)setMainRelaxedIdleDetection:(BOOL)enabled;
+ (BOOL)mainFastForwardCtrIdle;
+ (void)setMainFastForwardCtrIdle:(BOOL)enabled;

// Config > General
+ (BOOL)mainCpuThread;
+ (void)setMainCpuThread:(BOOL)enabled;
+ (BOOL)mainEnableCheats;
+ (void)setMainEnableCheats:(BOOL)enabled;
+ (BOOL)mainOverrideRegionSettings;
+ (void)setMainOverrideRegionSettings:(BOOL)enabled;
// Device-local Default ISO selection. No absolute path is persisted in synced Dolphin.ini.
// mainDefaultISO is the effective core boot key; selectionPath remains visible when unavailable.
+ (NSString*)mainDefaultISO;
+ (NSString*)defaultISOSelectionPath;
+ (BOOL)defaultISOSelectionIsAvailable;
+ (BOOL)setMainDefaultISO:(NSString*)path;
+ (void)clearMainDefaultISO;
+ (void)migrateLegacyDefaultISO;
// Revalidate after the previous run cleared CurrentRun. NO means a selected disc is unavailable.
+ (BOOL)prepareDefaultISOForBoot;

+ (BOOL)mainAutoDiscChange;
+ (void)setMainAutoDiscChange:(BOOL)enabled;
+ (BOOL)mainFastDiscSpeed;
+ (void)setMainFastDiscSpeed:(BOOL)enabled;
+ (BOOL)mainDSPThread;
+ (void)setMainDSPThread:(BOOL)enabled;
+ (NSInteger)mainFallbackRegion;
+ (NSInteger)defaultFallbackRegion;
+ (void)setMainFallbackRegion:(NSInteger)regionRaw;
+ (NSInteger)mainEmulationSpeedPercent;
+ (void)setMainEmulationSpeedPercent:(NSInteger)percent;

// Controllers > Touchscreen (iOS)
// The setters write the global (Base) value, dropping a CurrentRun copy the last title left behind,
// unless the running title overrides the setting (`is…GameOverride`); then they write CurrentRun,
// which lasts for this game only.
+ (float)mainTouchPadOpacity;
+ (void)setMainTouchPadOpacity:(float)opacity;
+ (NSInteger)mainTouchPadIRMode;
+ (void)setMainTouchPadIRMode:(NSInteger)mode;
/// YES while the running title has its own value (a per-game CurrentRun value or a game INI).
+ (BOOL)isMainTouchPadOpacityGameOverride;
+ (BOOL)isMainTouchPadIRModeGameOverride;

// Config > Advanced
/// The engine in effect, including a jitless boot's CurrentRun fallback to the Cached Interpreter.
+ (NSInteger)mainCpuCore;
/// The user's own engine choice (Base). Settings show and snapshot this one.
+ (NSInteger)mainCpuCoreBase;
/// Writes Base and saves, also while a game is loaded; outside a game it also drops a CurrentRun
/// copy.
+ (void)setMainCpuCore:(NSInteger)core;
/// Tests only: the CurrentRun engine a jitless boot sets for its run.
+ (void)setMainCpuCoreCurrentRunForTesting:(NSInteger)core;
+ (void)setEFBPrewarmCurrentRunForTesting:(BOOL)enabled;
+ (BOOL)mainMMU;
+ (void)setMainMMU:(BOOL)enabled;
+ (BOOL)mainPauseOnPanic;
+ (void)setMainPauseOnPanic:(BOOL)enabled;
+ (BOOL)mainAccurateCpuCache;
+ (void)setMainAccurateCpuCache:(BOOL)enabled;
+ (BOOL)mainDisableICache;
+ (void)setMainDisableICache:(BOOL)enabled;
// Cached Interpreter: block linking toggle

+ (BOOL)mainLowDCBZHack;
+ (void)setMainLowDCBZHack:(BOOL)enabled;
// Cached Interpreter: fast FP paths (experimental)
+ (BOOL)mainFpFast;
+ (void)setMainFpFast:(BOOL)enabled;
// Cached Interpreter: Apple-Silicon hot-loop software-prefetch (default on; A/B toggle)
+ (BOOL)mainCachedInterpreterPrefetch;
+ (void)setMainCachedInterpreterPrefetch:(BOOL)enabled;
// Cached Interpreter perf A/B knobs (apply on next game launch)
+ (BOOL)cirPicLoadStore;  // PIC direct-pointer load/store (default ON)
+ (void)setCirPicLoadStore:(BOOL)enabled;
+ (BOOL)cirSpecializedOps;  // specialized hot-op dispatch (default ON, self-validating)
+ (void)setCirSpecializedOps:(BOOL)enabled;
+ (BOOL)
    cirSpecializedOpsValidate;  // specialized-ops self-validation (default OFF, correctness pass)
+ (void)setCirSpecializedOpsValidate:(BOOL)enabled;
+ (BOOL)cirSpecializedFpLs;  // FP load/store specialization (default OFF, A/B-able)
+ (void)setCirSpecializedFpLs:(BOOL)enabled;
+ (BOOL)cirSpecializedFpArith;  // FP + paired-single ARITHMETIC dispatch specialization (default
                                // OFF, A/B-able)
+ (void)setCirSpecializedFpArith:(BOOL)enabled;
+ (BOOL)
    cirSpecializedPsq;  // psq quantized load/store dispatch specialization (default OFF, A/B-able)
+ (void)setCirSpecializedPsq:(BOOL)enabled;
+ (BOOL)cirMicroOpFusion;  // micro-op fusion (default OFF, experimental)
+ (void)setCirMicroOpFusion:(BOOL)enabled;
+ (BOOL)
    cirMicroOpFusionValidate;  // micro-op-fusion self-validation (default OFF, correctness pass)
+ (void)setCirMicroOpFusionValidate:(BOOL)enabled;
+ (BOOL)cirDeadFlagElim;  // dead CR-flag elimination (default OFF, experimental)
+ (void)setCirDeadFlagElim:(BOOL)enabled;
+ (BOOL)cirDeadFlagElimValidate;  // dead-flag-elim self-validation (default OFF, correctness pass)
+ (void)setCirDeadFlagElimValidate:(BOOL)enabled;
+ (BOOL)cirDeadFprfElim;  // dead FP-result-flags (FPRF) elimination (default OFF, experimental)
+ (void)setCirDeadFprfElim:(BOOL)enabled;
+ (BOOL)cirDeadFprfElimValidate;  // dead-FPRF-elim self-validation (default OFF, correctness pass)
+ (void)setCirDeadFprfElimValidate:(BOOL)enabled;
+ (BOOL)cirPsqFastPath;  // psq FLOAT fast-path (default OFF, experimental)
+ (void)setCirPsqFastPath:(BOOL)enabled;
+ (BOOL)cirPsqFastPathValidate;  // psq-fast-path self-validation (default OFF, correctness pass)
+ (void)setCirPsqFastPathValidate:(BOOL)enabled;
+ (BOOL)cirStoreLoopFF;  // counted-store-loop (memset) fast-path (default OFF, experimental)
+ (void)setCirStoreLoopFF:(BOOL)enabled;
+ (BOOL)cirStoreLoopFFValidate;  // store-loop fast-path self-validation (default OFF, slow)
+ (void)setCirStoreLoopFFValidate:(BOOL)enabled;
+ (BOOL)cirCacheLoopFF;  // cache-management loop (dcbf/dcbi/dcbst) fast-forward (default OFF)
+ (void)setCirCacheLoopFF:(BOOL)enabled;
+ (BOOL)cirCacheLoopFFValidate;  // cache-loop fast-forward self-validation (default OFF, slow)
+ (void)setCirCacheLoopFFValidate:(BOOL)enabled;
+ (BOOL)cirIrConstFusion;  // IR engine: constant-address fusion pass (default OFF; IR core only)
+ (void)setCirIrConstFusion:(BOOL)enabled;
+ (BOOL)cirIrConstFusionValidate;  // IR const-fusion self-validation (default OFF, slow)
+ (void)setCirIrConstFusionValidate:(BOOL)enabled;
+ (BOOL)cirPsNeon;  // NEON paired-single arithmetic fast-path (default OFF; both cores)
+ (void)setCirPsNeon:(BOOL)enabled;
+ (BOOL)cirPsNeonValidate;  // NEON paired-single self-validation (default OFF, slow)
+ (void)setCirPsNeonValidate:(BOOL)enabled;
+ (BOOL)cirIrMicroOpFusion;  // IR engine: micro-op fusion pass (default OFF; IR core only)
+ (void)setCirIrMicroOpFusion:(BOOL)enabled;
+ (BOOL)cirIrMicroOpFusionValidate;  // IR micro-op fusion self-validation (default OFF, slow)
+ (void)setCirIrMicroOpFusionValidate:(BOOL)enabled;
+ (BOOL)cirIrDeadFlagElim;  // IR engine: dead CR-flag elimination pass (default OFF; IR core only)
+ (void)setCirIrDeadFlagElim:(BOOL)enabled;
+ (BOOL)cirIrDeadFlagElimValidate;  // IR dead-flag elim self-validation (default OFF, slow)
+ (void)setCirIrDeadFlagElimValidate:(BOOL)enabled;
+ (BOOL)cirIrPicLoadStoreValidate;  // IR PIC load/store self-validation (default OFF, slow)
+ (void)setCirIrPicLoadStoreValidate:(BOOL)enabled;
+ (BOOL)cirIrSpecializedOpsValidate;  // IR specialized-ops self-validation (default OFF, slow)
+ (void)setCirIrSpecializedOpsValidate:(BOOL)enabled;
+ (BOOL)cirBlockLinking;  // block linking (default OFF, experimental)
+ (void)setCirBlockLinking:(BOOL)enabled;
+ (BOOL)cirBlockLinkingValidate;  // block-linking self-validation (default OFF, correctness pass)
+ (void)setCirBlockLinkingValidate:(BOOL)enabled;
+ (BOOL)cirDynLinking;  // dynamic inline-cached links for blr/bctr/bcx-fallthrough (default ON)
+ (void)setCirDynLinking:(BOOL)enabled;
+ (BOOL)cirMemMicroOps;  // integer load/stores packed into fused micro-op runs (default ON)
+ (void)setCirMemMicroOps:(BOOL)enabled;
+ (BOOL)cirRecordChaining;  // tape records tail-call each other instead of returning to the
                            // executor (default ON)
+ (void)setCirRecordChaining:(BOOL)enabled;
+ (BOOL)cirLongBlocks;  // blocks continue past not-taken branches and through b/bl (default ON)
+ (void)setCirLongBlocks:(BOOL)enabled;
+ (BOOL)cirQuantizedStores;
+ (void)setCirQuantizedStores:(BOOL)enabled;
+ (BOOL)cirQuantizedLoads;
+ (void)setCirQuantizedLoads:(BOOL)enabled;
+ (BOOL)cirPollCounters;
+ (void)setCirPollCounters:(BOOL)enabled;
+ (BOOL)cirLoadCompareFusion;
+ (void)setCirLoadCompareFusion:(BOOL)enabled;
+ (BOOL)cirNarrowLoadFusion;
+ (void)setCirNarrowLoadFusion:(BOOL)enabled;
+ (BOOL)cirCompareReturnFusion;
+ (void)setCirCompareReturnFusion:(BOOL)enabled;
+ (BOOL)cirUnsignedLoadFusion;
+ (void)setCirUnsignedLoadFusion:(BOOL)enabled;
+ (BOOL)cirIndexedReturnFusion;
+ (void)setCirIndexedReturnFusion:(BOOL)enabled;
+ (BOOL)cirOrderedLoadFusion;
+ (void)setCirOrderedLoadFusion:(BOOL)enabled;
+ (BOOL)cirSignedRegisterFusion;
+ (void)setCirSignedRegisterFusion:(BOOL)enabled;
+ (BOOL)cirSkipCacheHints;
+ (void)setCirSkipCacheHints:(BOOL)enabled;
+ (BOOL)cirPsqAddressFusion;
+ (void)setCirPsqAddressFusion:(BOOL)enabled;
+ (BOOL)cirMatrixLoads;
+ (void)setCirMatrixLoads:(BOOL)enabled;
+ (BOOL)cirRegisterBursts;
+ (void)setCirRegisterBursts:(BOOL)enabled;
+ (BOOL)cirMicroPairs;  // two adjacent micro-ops fused into one record (default ON)
+ (void)setCirMicroPairs:(BOOL)enabled;
+ (BOOL)cirDynTargetCache;
+ (void)setCirDynTargetCache:(BOOL)v;
+ (BOOL)cirGatherPipeCopyFusion;  // lbz/stb runs into the write-gather pipe fused into one record
                                  // (default ON)
+ (void)setCirGatherPipeCopyFusion:(BOOL)enabled;
+ (BOOL)stallMetrics;  // CPU-thread stall instrumentation (default ON, <0.5% overhead)
+ (void)setStallMetrics:(BOOL)enabled;
+ (BOOL)frameHitchTiming;
+ (void)setFrameHitchTiming:(BOOL)enabled;
+ (BOOL)mainOverclockEnable;
+ (void)setMainOverclockEnable:(BOOL)enabled;
+ (NSInteger)mainOverclockPercent;
+ (void)setMainOverclockPercent:(NSInteger)percent;
+ (BOOL)mainViOverclockEnable;
+ (void)setMainViOverclockEnable:(BOOL)enabled;
+ (NSInteger)mainViOverclockPercent;
+ (void)setMainViOverclockPercent:(NSInteger)percent;
// The user's own clock settings: the Base layer, ignoring the adaptive clock's CurrentRun values.
// Settings screens seed from these; the getters above return the effective (resolved) clock.
+ (BOOL)mainOverclockEnableBase;
+ (NSInteger)mainOverclockPercentBase;
+ (BOOL)mainViOverclockEnableBase;
+ (NSInteger)mainViOverclockPercentBase;
+ (BOOL)mainRamOverrideEnable;
+ (void)setMainRamOverrideEnable:(BOOL)enabled;
+ (NSInteger)mainMem1SizeMB;
+ (void)setMainMem1SizeMB:(NSInteger)mb;
+ (NSInteger)mainMem2SizeMB;
+ (void)setMainMem2SizeMB:(NSInteger)mb;
+ (BOOL)mainCustomRtcEnable;
+ (void)setMainCustomRtcEnable:(BOOL)enabled;
+ (NSInteger)mainCustomRtcValue;
+ (void)setMainCustomRtcValue:(NSInteger)unixSeconds;

// Config > Interface
+ (BOOL)mainUseBuiltInTitleDatabase;
+ (void)setMainUseBuiltInTitleDatabase:(BOOL)enabled;
+ (BOOL)mainUseGameCovers;
+ (void)setMainUseGameCovers:(BOOL)enabled;
+ (BOOL)mainConfirmOnStop;
+ (void)setMainConfirmOnStop:(BOOL)enabled;
+ (BOOL)mainUsePanicHandlers;
+ (void)setMainUsePanicHandlers:(BOOL)enabled;
+ (BOOL)mainOSDMessages;
+ (void)setMainOSDMessages:(BOOL)enabled;

// Config > Audio
+ (NSArray<NSString*>*)audioBackends;
+ (NSString*)audioBackend;
+ (void)setAudioBackend:(NSString*)backend;
+ (NSInteger)audioVolume;
+ (void)setAudioVolume:(NSInteger)percent;
// Mixer timing (MAIN_AUDIO_BUFFER_SIZE / FILL_GAPS / PRESERVE_PITCH; the Mixer reads these live).
+ (NSInteger)audioBufferSizeMs;
+ (void)setAudioBufferSizeMs:(NSInteger)ms;
+ (BOOL)audioFillGaps;
+ (void)setAudioFillGaps:(BOOL)enabled;
+ (BOOL)audioPreservePitch;
+ (void)setAudioPreservePitch:(BOOL)enabled;
+ (BOOL)audioMuteOnDisabledSpeedLimit;
+ (void)setAudioMuteOnDisabledSpeedLimit:(BOOL)enabled;
// Also re-applies the AVAudioSession category, so the change is live.
+ (BOOL)audioMuteSwitchObey;
+ (void)setAudioMuteSwitchObey:(BOOL)obey;
// Surround (MAIN_DPL2_DECODER / MAIN_DPL2_QUALITY 0...3) and the AVAudioEngine spatial options.
+ (BOOL)audioSurround;
+ (void)setAudioSurround:(BOOL)enabled;
+ (NSInteger)audioSurroundQuality;
+ (void)setAudioSurroundQuality:(NSInteger)quality;
+ (BOOL)audioSpatial;
+ (void)setAudioSpatial:(BOOL)enabled;
+ (BOOL)audioSpatialHeadTracking;
+ (void)setAudioSpatialHeadTracking:(BOOL)enabled;
// Shared filter chain (MAIN_AUDIO_FX_*), read live by both backends.
+ (BOOL)audioFXDelayEnabled;
+ (void)setAudioFXDelayEnabled:(BOOL)enabled;
+ (NSInteger)audioFXDelayMs;
+ (void)setAudioFXDelayMs:(NSInteger)ms;
+ (double)audioFXDelayFeedback;
+ (void)setAudioFXDelayFeedback:(double)feedback;
+ (BOOL)audioFXCrushEnabled;
+ (void)setAudioFXCrushEnabled:(BOOL)enabled;
+ (NSInteger)audioFXCrushBits;
+ (void)setAudioFXCrushBits:(NSInteger)bits;
+ (NSInteger)audioFXCrushDownsample;
+ (void)setAudioFXCrushDownsample:(NSInteger)factor;
+ (BOOL)audioFXEQEnabled;
+ (void)setAudioFXEQEnabled:(BOOL)enabled;
+ (double)audioFXEQLowDb;
+ (void)setAudioFXEQLowDb:(double)db;
+ (double)audioFXEQMidDb;
+ (void)setAudioFXEQMidDb:(double)db;
+ (double)audioFXEQHighDb;
+ (void)setAudioFXEQHighDb:(double)db;
// One-time: moves the old ca_fx_* UserDefaults into the MAIN_AUDIO_FX_* keys and deletes them.
+ (void)migrateLegacyAudioEffectDefaults;

// Config > GameCube
+ (BOOL)mainSkipIPL;
+ (void)setMainSkipIPL:(BOOL)enabled;
+ (NSInteger)mainGCLanguage;
+ (void)setMainGCLanguage:(NSInteger)lang;
// YES if MAIN_GC_LANGUAGE has ever been explicitly persisted to the Base layer
// (i.e. the user picked a language). NO means the value is still the compiled
// default and the UI may derive a locale-based default instead. (Bug 6)
+ (BOOL)mainGCLanguageIsSet;
// MAIN_SLOT_B is the Microphone (YES) or None (NO). Boot-time: the EXI device is created at start.
+ (BOOL)mainSlotBMicrophone;
+ (void)setMainSlotBMicrophone:(BOOL)enabled;

// Config > Wii (SYSCONF and MAIN)
+ (BOOL)sysconfPAL60;
+ (void)setSysconfPAL60:(BOOL)enabled;
+ (BOOL)sysconfScreensaver;
+ (void)setSysconfScreensaver:(BOOL)enabled;
+ (BOOL)mainWiiKeyboard;
+ (void)setMainWiiKeyboard:(BOOL)enabled;
+ (BOOL)mainWiiWiiLinkEnable;
+ (void)setMainWiiWiiLinkEnable:(BOOL)enabled;
+ (BOOL)mainWiiSDCard;
+ (void)setMainWiiSDCard:(BOOL)enabled;
+ (BOOL)mainAllowSDWrites;
+ (void)setMainAllowSDWrites:(BOOL)enabled;
+ (BOOL)mainWiiSDCardEnableFolderSync;
+ (void)setMainWiiSDCardEnableFolderSync:(BOOL)enabled;
+ (BOOL)sysconfWidescreen;
+ (void)setSysconfWidescreen:(BOOL)enabled;
+ (NSInteger)sysconfLanguage;
+ (void)setSysconfLanguage:(NSInteger)lang;
+ (NSInteger)sysconfSoundMode;
+ (void)setSysconfSoundMode:(NSInteger)mode;
+ (NSInteger)sysconfSensorBarPosition;
+ (void)setSysconfSensorBarPosition:(NSInteger)pos;
+ (NSInteger)sysconfSensorBarSensitivity;
+ (void)setSysconfSensorBarSensitivity:(NSInteger)sens;

// Per-game (CurrentRun layer) overrides. They live only for the running title: BootManager clears
// the CurrentRun layer at every boot, and nothing here touches the persisted Base config.
+ (void)setCurrentRunGfxWidescreenHack:(BOOL)enabled;
// Drops the running game's copy, so the player's own setting shows again. Never touches Base.
+ (void)clearCurrentRunGfxWidescreenHack;
+ (void)setCurrentRunMainTouchPadIRMode:(NSInteger)mode;
+ (void)setCurrentRunMainTouchPadOpacity:(float)opacity;
+ (void)setCurrentRunSysconfSensorBarSensitivity:(NSInteger)sens;
+ (NSInteger)sysconfSpeakerVolume;
+ (void)setSysconfSpeakerVolume:(NSInteger)vol;
+ (BOOL)sysconfWiimoteMotor;
+ (void)setSysconfWiimoteMotor:(BOOL)enabled;

// RetroAchievements (Config + control)
#if USE_RETRO_ACHIEVEMENTS
+ (BOOL)raEnabled;
+ (void)setRaEnabled:(BOOL)enabled;
+ (NSString*)raUsername;
+ (void)setRaUsername:(NSString*)username;
+ (BOOL)raHardcoreEnabled;
+ (void)setRaHardcoreEnabled:(BOOL)enabled;
+ (BOOL)raUnofficialEnabled;
+ (void)setRaUnofficialEnabled:(BOOL)enabled;
+ (BOOL)raEncoreEnabled;
+ (void)setRaEncoreEnabled:(BOOL)enabled;
+ (BOOL)raSpectatorEnabled;
+ (void)setRaSpectatorEnabled:(BOOL)enabled;
+ (BOOL)raDiscordPresenceEnabled;
+ (void)setRaDiscordPresenceEnabled:(BOOL)enabled;
+ (BOOL)raProgressEnabled;
+ (void)setRaProgressEnabled:(BOOL)enabled;
+ (NSString*)raHostURL;
+ (void)setRaHostURL:(NSString*)url;
+ (BOOL)raHasAPIToken;
+ (void)raInit;
+ (void)raShutdown;
+ (void)raLogin:(NSString*)password;
+ (void)raLogout;
#endif

// Controllers > Types
+ (NSInteger)gcPortDeviceForPort:(NSInteger)portOneBased;
+ (void)setGCPortDeviceForPort:(NSInteger)portOneBased device:(NSInteger)device;
+ (NSInteger)wiimoteSourceForIndex:(NSInteger)indexOneBased;
+ (void)setWiimoteSourceForIndex:(NSInteger)indexOneBased source:(NSInteger)source;

// Graphics > Enhancements
+ (BOOL)gfxEnhanceForceTrueColor;
+ (void)setGfxEnhanceForceTrueColor:(BOOL)enabled;
+ (BOOL)gfxEnhanceDisableCopyFilter;
+ (void)setGfxEnhanceDisableCopyFilter:(BOOL)enabled;
+ (NSInteger)gfxEnhanceAnisotropySamples;
+ (void)setGfxEnhanceAnisotropySamples:(NSInteger)samples;

// Arbitrary mipmap detection
+ (BOOL)gfxEnhanceArbitraryMipmapDetection;
+ (void)setGfxEnhanceArbitraryMipmapDetection:(BOOL)enabled;
+ (float)gfxEnhanceArbitraryMipmapDetectionThreshold;
+ (void)setGfxEnhanceArbitraryMipmapDetectionThreshold:(float)threshold;
// HDR output
+ (BOOL)gfxEnhanceHDROutput;
+ (void)setGfxEnhanceHDROutput:(BOOL)enabled;
// Anti-aliasing (MSAA = sample count u32; SSAA = bool). Backend clamps unsupported sample counts.
+ (NSInteger)gfxMsaa;
+ (void)setGfxMsaa:(NSInteger)samples;
+ (BOOL)gfxSsaa;
+ (void)setGfxSsaa:(BOOL)enabled;
// Output resampling mode (OutputResamplingMode enum, 0=Default..6=AreaSampling)
+ (NSInteger)gfxEnhanceOutputResampling;
+ (void)setGfxEnhanceOutputResampling:(NSInteger)mode;

// MetalFX spatial upscaling of the picture to the screen (Metal backend). Supported is false before
// iOS 16 / tvOS 27.2, in the simulators and on GPUs without MetalFX; the row and the pause tile are
// hidden there. Apple TV on tvOS 27.2 or later with a MetalFX-capable GPU shows them.
+ (BOOL)gfxMetalFXSpatialUpscaleSupported;
+ (BOOL)gfxMetalFXSpatialUpscale;
+ (void)setGfxMetalFXSpatialUpscale:(BOOL)enabled;

// Graphics > Hacks
+ (BOOL)gfxHackEfbAccessEnable;
+ (void)setGfxHackEfbAccessEnable:(BOOL)enabled;
+ (BOOL)gfxHackSkipEfbCopyToRam;
+ (void)setGfxHackSkipEfbCopyToRam:(BOOL)enabled;
+ (BOOL)gfxHackSkipXfbCopyToRam;
+ (void)setGfxHackSkipXfbCopyToRam:(BOOL)enabled;
+ (BOOL)gfxHackImmediateXfb;
+ (void)setGfxHackImmediateXfb:(BOOL)enabled;
+ (BOOL)gfxHackCopyEfbScaled;
+ (void)setGfxHackCopyEfbScaled:(BOOL)enabled;
+ (BOOL)gfxHackEfbEmulateFormatChanges;
+ (void)setGfxHackEfbEmulateFormatChanges:(BOOL)enabled;
+ (BOOL)gfxHackVertexRounding;
+ (void)setGfxHackVertexRounding:(BOOL)enabled;
+ (BOOL)gfxHackForceProgressive;
+ (void)setGfxHackForceProgressive:(BOOL)enabled;
+ (BOOL)gfxHackDeferEfbCopies;
+ (void)setGfxHackDeferEfbCopies:(BOOL)enabled;
// iCube: ARM64 NEON texture decoder (default on; A/B toggle)
+ (BOOL)gfxHackNeonTextureDecode;
+ (void)setGfxHackNeonTextureDecode:(BOOL)enabled;
+ (NSInteger)gfxHackViSkipMode;
+ (void)setGfxHackViSkipMode:(NSInteger)mode;
+ (BOOL)gfxHackViDecimateInterlace;
+ (void)setGfxHackViDecimateInterlace:(BOOL)enabled;
+ (BOOL)gfxHackFastTextureSampling;
+ (void)setGfxHackFastTextureSampling:(BOOL)enabled;
+ (BOOL)gfxHackFastMath;
+ (void)setGfxHackFastMath:(BOOL)enabled;
+ (BOOL)gfxUseComputeEfbXfb;
+ (void)setGfxUseComputeEfbXfb:(BOOL)enabled;
+ (BOOL)gfxUseComputeVertexDecode;
+ (void)setGfxUseComputeVertexDecode:(BOOL)enabled;
+ (BOOL)gfxHackNoMipmapping;
+ (void)setGfxHackNoMipmapping:(BOOL)enabled;
+ (BOOL)gfxHackEarlyXfbOutput;
+ (void)setGfxHackEarlyXfbOutput:(BOOL)enabled;
+ (BOOL)gfxHackSkipDuplicateXFBs;
+ (void)setGfxHackSkipDuplicateXFBs:(BOOL)enabled;
+ (BOOL)gfxHackBboxEnable;
+ (void)setGfxHackBboxEnable:(BOOL)enabled;
// iCube bbox latch: 0=Latched (perf default, 1-frame-stale snapshot), 1=Force Sync (exact, stalls
// CPU)
+ (NSInteger)gfxBboxSyncMode;
+ (void)setGfxBboxSyncMode:(NSInteger)mode;
+ (BOOL)gfxBackendSupportsBoundingBox;
+ (NSInteger)gfxSafeTextureCacheColorSamples;
+ (void)setGfxSafeTextureCacheColorSamples:(NSInteger)samples;

// Graphics > Advanced
// Performance Statistics
+ (BOOL)gfxShowFPS;
+ (void)setGfxShowFPS:(BOOL)enabled;
+ (BOOL)gfxShowVPS;
+ (void)setGfxShowVPS:(BOOL)enabled;
+ (BOOL)gfxShowSpeed;
+ (void)setGfxShowSpeed:(BOOL)enabled;
+ (BOOL)gfxShowFTimes;
+ (void)setGfxShowFTimes:(BOOL)enabled;
+ (BOOL)gfxShowVTimes;
+ (void)setGfxShowVTimes:(BOOL)enabled;
+ (BOOL)gfxShowGraphs;
+ (void)setGfxShowGraphs:(BOOL)enabled;
+ (BOOL)gfxLogRenderTimeToFile;
+ (void)setGfxLogRenderTimeToFile:(BOOL)enabled;
+ (BOOL)gfxShowSpeedColors;
+ (void)setGfxShowSpeedColors:(BOOL)enabled;

// Metal present/upload strategy (TriState: 0=Off, 1=On, 2=Auto)
+ (NSInteger)gfxMtlUsePresentDrawable;
+ (void)setGfxMtlUsePresentDrawable:(NSInteger)mode;
+ (NSInteger)gfxMtlManuallyUploadBuffers;
+ (void)setGfxMtlManuallyUploadBuffers:(NSInteger)mode;

// Debugging
+ (BOOL)gfxOverlayStats;
+ (void)setGfxOverlayStats:(BOOL)enabled;
+ (BOOL)gfxEnableValidationLayer;
+ (void)setGfxEnableValidationLayer:(BOOL)enabled;
// Wireframe rendering (debug-only diagnostic)
+ (BOOL)gfxWireframe;
+ (void)setGfxWireframe:(BOOL)enabled;

// Utility
+ (BOOL)gfxHiresTextures;
+ (void)setGfxHiresTextures:(BOOL)enabled;
+ (BOOL)gfxCacheHiresTextures;
+ (void)setGfxCacheHiresTextures:(BOOL)enabled;
+ (BOOL)gfxHackDisableCopyToVRAM;
+ (void)setGfxHackDisableCopyToVRAM:(BOOL)enabled;
+ (BOOL)gfxModsEnable;
+ (void)setGfxModsEnable:(BOOL)enabled;

// Misc
+ (BOOL)gfxCrop;
+ (void)setGfxCrop:(BOOL)enabled;
+ (BOOL)sysconfProgressiveScan;
+ (void)setSysconfProgressiveScan:(BOOL)enabled;

// Shader Threads
+ (NSInteger)gfxShaderCompilerThreads;
+ (void)setGfxShaderCompilerThreads:(NSInteger)value;
+ (NSInteger)gfxShaderPrecompilerThreads;
+ (void)setGfxShaderPrecompilerThreads:(NSInteger)value;

// Experimental
+ (BOOL)gfxHackEfbDeferInvalidation;
+ (void)setGfxHackEfbDeferInvalidation:(BOOL)enabled;

// Rendering (existing advanced toggles)
+ (BOOL)gfxFastDepthCalc;
+ (void)setGfxFastDepthCalc:(BOOL)enabled;
+ (BOOL)gfxEnablePixelLighting;
+ (void)setGfxEnablePixelLighting:(BOOL)enabled;
+ (BOOL)gfxBackendMultithreading;
+ (void)setGfxBackendMultithreading:(BOOL)enabled;
+ (BOOL)gfxShaderCache;
+ (void)setGfxShaderCache:(BOOL)enabled;
+ (BOOL)gfxSaveTextureCacheToState;
+ (void)setGfxSaveTextureCacheToState:(BOOL)enabled;
+ (BOOL)gfxPreferVSForLinePointExpansion;
+ (void)setGfxPreferVSForLinePointExpansion:(BOOL)enabled;
+ (BOOL)gfxCpuCull;
+ (void)setGfxCpuCull:(BOOL)enabled;

+ (void)resetAllToDefaults NS_SWIFT_NAME(resetAllToDefaults());
// Delete interpreter, idle and prefetch overrides from the Base and CurrentRun layers, so each one
// is back on its compiled default (the recommended set), then save.
+ (void)resetCirOptimizationsToDefaults NS_SWIFT_NAME(resetCirOptimizationsToDefaults());

// The Base layer (what Dolphin.ini, GFX.ini, ... hold) as "<system>.<section>.<key>" -> stored
// string, e.g. "Dolphin.Core.Overclock" -> "0.6". Used by the one-time settings repair.
+ (NSDictionary<NSString*, NSString*>*)baseLayerSnapshot NS_SWIFT_NAME(baseLayerSnapshot());
// Delete these "<system>.<section>.<key>" keys from the Base layer (matched case-insensitively);
// returns the ones that were present, with their old values. Does not save.
+ (NSDictionary<NSString*, NSString*>*)deleteBaseLayerKeys:(NSArray<NSString*>*)keys
    NS_SWIFT_NAME(deleteBaseLayerKeys(_:));
// What Dolphin.ini and GFX.ini hold on disk right now, keyed like baseLayerSnapshot. Config::Save
// reports no failure, so SettingsRepair reads the files back to see whether its deletions stuck.
// A missing file contributes nothing; nil when a file exists but cannot be read, since then
// nothing is verified.
+ (nullable NSDictionary<NSString*, NSString*>*)
    savedBaseConfigSnapshot NS_SWIFT_NAME(savedBaseConfigSnapshot());
// Tests only: make the Base layer hold exactly `snapshot` (a baseLayerSnapshot from earlier):
// keys added since are deleted, changed and deleted ones put back. Does not save.
+ (void)restoreBaseLayerSnapshot:(NSDictionary<NSString*, NSString*>*)snapshot
    NS_SWIFT_NAME(restoreBaseLayerSnapshot(_:));

// Flush the in-memory Base config layer to disk. Most setters write Base via
// SetBaseOrCurrent but do NOT Save() per-toggle, so settings only survive a relaunch
// if something flushes. Call this on app background to persist any pending changes.
+ (void)flushSettingsToDisk NS_SWIFT_NAME(flushSettingsToDisk());

// Posted (coalesced, on the main thread) whenever Dolphin's Config changes — see
// startConfigAutoSyncBridge. Single cross-language source of truth for the name (Swift imports it
// as a Notification.Name); never spell the string inline. Observers re-read live Config.
extern NSNotificationName const DOLConfigChangedNotification;

// Register the global Config-changed hook (settings-sync backbone): debounced auto-save of menu
// changes (so settings persist between runs) + a coalesced DOLConfigChangedNotification (so open
// settings UI re-reads live Config after resets / external changes). Call once at app launch.
+ (void)startConfigAutoSyncBridge NS_SWIFT_NAME(startConfigAutoSyncBridge());

// Main.EmulatedUSBDevices (subset for iOS)
+ (BOOL)mainEmulateSkylanderPortal;
+ (void)setMainEmulateSkylanderPortal:(BOOL)enabled;
+ (BOOL)mainEmulateWiiSpeak;
+ (void)setMainEmulateWiiSpeak:(BOOL)enabled;
+ (BOOL)mainWiiSpeakMuted;
+ (void)setMainWiiSpeakMuted:(BOOL)muted;
// -50...50 dB gain applied to captured samples.
+ (NSInteger)mainWiiSpeakVolumeModifier;
+ (void)setMainWiiSpeakVolumeModifier:(NSInteger)db;
+ (NSInteger)skylanderLoadFromPath:(NSString*)path;
+ (BOOL)skylanderRemoveAtSlot:(NSInteger)slot;
+ (void)skylanderClearAll;

// DSU (Cemuhook DualShock UDP) Client Settings
// Enable/disable DSU client backend in ControllerInterface
+ (BOOL)dsuClientEnabled;
+ (void)setDsuClientEnabled:(BOOL)enabled;
// Raw servers string (format: "desc:address:port;...")
+ (NSString*)dsuServersString;
+ (void)setDsuServersString:(NSString*)servers;
// Parsed helpers for Swift UI
+ (NSArray<NSDictionary<NSString*, id>*>*)
    dsuServersParsed;  // keys: description, address, port(NSNumber)
+ (void)addDsuServer:(NSString*)desc address:(NSString*)address port:(NSInteger)port;
+ (void)removeDsuServerAtIndex:(NSInteger)index;
// Debug metrics
+ (NSUInteger)dsuClientRxCount;

@end

NS_ASSUME_NONNULL_END
