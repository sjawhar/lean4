# Round-2 census allowlist candidates: public callers of the new seeds, with reasons from the code (file:line at
# the round-2 head's parent 560e52c8b5). Only entries the census data reports go in.
REC = 'recording readers'
OWN = "readers of the module's own data, or of nothing: they hand no imported data to the caller"
SWITCH = 'recording switches that can only add records'
ENTRIES = [
  (REC, 'Lean.EnvExtension.modifyState', "records noteUsageState (usageStateWrapper) before it hands the state to f, Environment.lean:1982-1986"),
  (REC, 'Lean.PersistentEnvExtension.modifyState', "records recordStateRead before it hands the state to f, Environment.lean:2493-2497"),
  (OWN, 'Lean.EnvExtension.setState', "replaces the state with the caller's value through a fixed callback that ignores the old state, Environment.lean:1992-1994"),
  (OWN, 'Lean.PersistentEnvExtension.setState', "replaces the state field with the caller's value through a fixed callback, Environment.lean:2468-2470"),
  (OWN, 'Lean.SimplePersistentEnvExtension.setState', "a fixed callback keeps the local-entry list and replaces the rest with the caller's value; no imported state reaches the caller, EnvExtension.lean:109-110"),
  (OWN, 'Lean.PersistentEnvExtension.addEntry', "hands the state to the extension's own registered addEntryFn, Environment.lean:2428-2434; what it makes reaches code only through getters that record, or through the export, which records a read of the imported state (usageStateExporter, Environment.lean:2594)"),
  (OWN, 'Lean.registerEnvExtension', "registers a new extension, refused after initialization (Environment.lean:2121-2122); it touches only that extension's index"),
  (OWN, 'Lean.registerPersistentEnvExtensionWithPolicyUnsafe', "registers a new persistent extension at initialization and sets the read policy of that new extension's index alone (registerUsageExtensionNative ext.idx, Environment.lean:2591-2593)"),
  (OWN, 'Lean.registerPersistentEnvExtensionUnsafe', "registerPersistentEnvExtensionWithPolicyUnsafe with the default policy, Environment.lean:2608-2612"),
  (OWN, 'Lean.ModuleUsage.prepareReadRecording', "registers the fixed list of digested tables (digestedOwnTables and exportedAxiomsExt, ModuleUsage.lean:72-74); a caller cannot choose the list"),
  (SWITCH, 'Lean.enableUsageRecording', "switches recording on, UsedByChecks.lean:41-43"),
  (SWITCH, 'Lean.usageRecordingEnabled', "reads the recording flag, UsedByChecks.lean:46-47"),
  (SWITCH, 'Lean.recordUsedName', "adds a name to the recorded set while recording is on, UsedByChecks.lean:69-70"),
  (SWITCH, 'Lean.usedNames', "returns the names recorded, which the usage writer writes, UsedByChecks.lean:73-74"),
  (SWITCH, 'Lean.recordSpecLookup', "adds a key while recording is on, UsedByChecks.lean:81-82"),
  (SWITCH, 'Lean.lookedUpSpecKeys', "returns the keys recorded, UsedByChecks.lean:85-86"),
  (SWITCH, 'Lean.recordCompilerCode', "sets the flag that makes every digested import an extra use of the module (fails closed), UsedByChecks.lean:257-258"),
  (SWITCH, 'Lean.compilerCodeSeen', "reads that flag, UsedByChecks.lean:261-262"),
  (SWITCH, 'Lean.withPluginLoading', "sets the plugin flag for the duration of act and clears it after; while it is set a resolved name records compiler code (ResolveName.lean:47), so it only adds records, UsedByChecks.lean:268-270"),
  (SWITCH, 'Lean.pluginLoading', "reads the plugin flag, UsedByChecks.lean:274-275"),
  (SWITCH, 'Lean.recordHintsIfCompiling', "adds hints inside a compile, UsedByChecks.lean:294-295"),
  (SWITCH, 'Lean.compileHints', "returns the hints recorded, UsedByChecks.lean:298-299"),
  (SWITCH, 'Lean.recordDeclConsts', "adds a declaration's constants while recording is on, UsedByChecks.lean:340-341"),
  (SWITCH, 'Lean.recordedDeclConsts', "returns the declaration constants recorded, UsedByChecks.lean:344-345"),
  (SWITCH, 'Lean.extraModUsesByChecks', "returns the extra module uses recorded, ExtraModUses.lean:105-106"),
  (SWITCH, 'Lean.recordExtraModUseCore', "adds an extra module use, ExtraModUses.lean:108-117"),
  (SWITCH, 'Lean.recordExtraModUse', "adds an extra module use, ExtraModUses.lean:126-131"),
]
