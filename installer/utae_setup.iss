#ifndef AppVersion
  #define AppVersion "1.0.0"
#endif
#ifndef SourceDir
  #define SourceDir "..\Utae-Windows-Portable"
#endif

[Setup]
AppId={{8F6E2B3D-9C4A-4D7E-A1E2-5B3F9E4A1C20}
AppName=Utae
AppVersion={#AppVersion}
AppPublisher=Utae Project
DefaultDirName={autopf}\Utae
DefaultGroupName=Utae
DisableProgramGroupPage=auto
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=dialog
SetupIconFile=..\app\platform_overrides\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\utae.exe
OutputDir=..\dist
OutputBaseFilename=Utae-Windows-Setup
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
CloseApplications=yes
RestartApplications=no

[Languages]
Name: "default"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "创建桌面快捷方式"; GroupDescription: "附加快捷方式:"
Name: "startmenuicon"; Description: "创建开始菜单快捷方式"; GroupDescription: "附加快捷方式:"

[Files]
Source: "{#SourceDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs; Excludes: ".venv\*,.venv,Utae_Data\*,Utae_Data,.env,config.json,cookies.txt,.git\*,.git,__pycache__\*,__pycache__,*.pyc,*.pyo,*.log,*.tmp"

[Icons]
Name: "{autoprograms}\Utae\Utae"; Filename: "{app}\utae.exe"; Tasks: startmenuicon
Name: "{autoprograms}\Utae\初始化制歌引擎"; Filename: "{app}\engine\setup_env.bat"; Parameters: "--cn-mirror"; WorkingDir: "{app}\engine"; Tasks: startmenuicon
Name: "{autoprograms}\Utae\放行局域网防火墙"; Filename: "{app}\allow_firewall.bat"; Parameters: """{app}\utae.exe"""; WorkingDir: "{app}"; Tasks: startmenuicon
Name: "{autoprograms}\Utae\卸载 Utae"; Filename: "{uninstallexe}"; Tasks: startmenuicon
Name: "{autodesktop}\Utae"; Filename: "{app}\utae.exe"; Tasks: desktopicon

[Run]
Filename: "{app}\utae.exe"; Description: "立即启动 Utae"; Flags: nowait postinstall skipifsilent runasoriginaluser

[UninstallDelete]
; 仅保留必然属于程序本体的无害 Python 字节码与测试缓存；其余项均在 [Code] 中按用户勾选安全清理
Type: filesandordirs; Name: "{app}\engine\__pycache__"
Type: filesandordirs; Name: "{app}\engine\core\__pycache__"
Type: filesandordirs; Name: "{app}\engine\.pytest_cache"

[Code]
function GetFileAttributesW(lpFileName: String): DWORD;
  external 'GetFileAttributesW@kernel32.dll stdcall';

function SetFileAttributesW(lpFileName: String; dwFileAttributes: DWORD): BOOL;
  external 'SetFileAttributesW@kernel32.dll stdcall';

var
  CachedUtaeDataDir: String;
  CachedDataRuntimeDir: String;
  CachedExternalVenvDir: String;
  CachedCustomEnvRoot: String;
  CachedUvCacheDir: String;
  CachedUvPythonDir: String;
  CachedOllamaModelsEnv: String;

  UninstallCheckList: TNewCheckListBox;
  ItemIsShared: array of Boolean;

  OptCleanPrefs: Boolean;
  OptCleanFirewall: Boolean;
  OptCleanLocalVenv: Boolean;
  OptCleanExternalRuntime: Boolean;
  OptCleanModels: Boolean;
  OptCleanSongsAndConfig: Boolean;
  OptCleanUserData: Boolean;
  OptCleanUvCache: Boolean;
  OptCleanUvPython: Boolean;
  OptCleanOllamaEnv: Boolean;

function NormalizeLocalPath(const RawPath: String): String;
var
  P: String;
begin
  P := Trim(RawPath);
  StringChangeEx(P, '/', '\', True);
  P := RemoveBackslashUnlessRoot(P);
  Result := P;
end;

function IsAbsoluteLocalDir(const Dir: String): Boolean;
var
  DriveCh: Char;
  Padded: String;
begin
  Result := False;
  if Length(Dir) <= 3 then
    Exit;
  DriveCh := Dir[1];
  if not (((DriveCh >= 'A') and (DriveCh <= 'Z')) or ((DriveCh >= 'a') and (DriveCh <= 'z'))) then
    Exit;
  if (Dir[2] <> ':') or (Dir[3] <> '\') then
    Exit;
  Padded := '\' + Dir + '\';
  if (Pos('\..\', Padded) > 0) or (Pos('\.\', Padded) > 0) then
    Exit;
  Result := True;
end;

function IsReparsePoint(const Path: String): Boolean;
var
  Attr: DWORD;
begin
  Result := False;
  if Trim(Path) = '' then
    Exit;
  Attr := GetFileAttributesW(Path);
  Result := (Attr <> $FFFFFFFF) and ((Attr and $0400) <> 0);
end;

function IsPathEqualOrUnder(const Candidate, BaseDir: String): Boolean;
var
  NormCand, NormBase, BaseWithSlash: String;
begin
  Result := False;
  NormCand := NormalizeLocalPath(Candidate);
  NormBase := NormalizeLocalPath(BaseDir);
  if (NormCand = '') or (NormBase = '') then
    Exit;
  if CompareText(NormCand, NormBase) = 0 then
  begin
    Result := True;
    Exit;
  end;
  BaseWithSlash := AddBackslash(NormBase);
  if Length(NormCand) >= Length(BaseWithSlash) then
    Result := CompareText(Copy(NormCand, 1, Length(BaseWithSlash)), BaseWithSlash) = 0;
end;

function ContainsGitMarker(const Dir: String): Boolean;
var
  BaseDir: String;
begin
  Result := False;
  if Trim(Dir) = '' then
    Exit;
  BaseDir := AddBackslash(NormalizeLocalPath(Dir));
  if DirExists(BaseDir + '.git') or FileExists(BaseDir + '.git') then
    Result := True;
end;

function IsHexChar(Ch: Char): Boolean;
begin
  Result :=
    ((Ch >= '0') and (Ch <= '9')) or
    ((Ch >= 'a') and (Ch <= 'f')) or
    ((Ch >= 'A') and (Ch <= 'F'));
end;

function ReadJsonStringLiteral(const Content: String; StartQuotePos: Integer; var OutStr: String; var NextPos: Integer): Boolean;
var
  I, Len, Code: Integer;
  Ch, NextCh: Char;
  Hex4: String;
begin
  Result := False;
  OutStr := '';
  NextPos := StartQuotePos;
  Len := Length(Content);
  if (StartQuotePos < 1) or (StartQuotePos > Len) or (Content[StartQuotePos] <> '"') then
    Exit;

  I := StartQuotePos + 1;
  while I <= Len do
  begin
    Ch := Content[I];
    if (Ch = '\') and (I < Len) then
    begin
      NextCh := Content[I + 1];
      if NextCh = '\' then
      begin
        OutStr := OutStr + '\';
        I := I + 2;
      end
      else if NextCh = '/' then
      begin
        OutStr := OutStr + '/';
        I := I + 2;
      end
      else if NextCh = '"' then
      begin
        OutStr := OutStr + '"';
        I := I + 2;
      end
      else if NextCh = 'b' then
      begin
        OutStr := OutStr + #8;
        I := I + 2;
      end
      else if NextCh = 'f' then
      begin
        OutStr := OutStr + #12;
        I := I + 2;
      end
      else if NextCh = 'n' then
      begin
        OutStr := OutStr + #10;
        I := I + 2;
      end
      else if NextCh = 'r' then
      begin
        OutStr := OutStr + #13;
        I := I + 2;
      end
      else if NextCh = 't' then
      begin
        OutStr := OutStr + #9;
        I := I + 2;
      end
      else if ((NextCh = 'u') or (NextCh = 'U')) and (I + 5 <= Len) then
      begin
        Hex4 := Copy(Content, I + 2, 4);
        if IsHexChar(Hex4[1]) and IsHexChar(Hex4[2]) and IsHexChar(Hex4[3]) and IsHexChar(Hex4[4]) then
        begin
          Code := StrToIntDef('$' + Hex4, -1);
          if (Code > 0) and (Code <= $FFFF) then
          begin
            OutStr := OutStr + Chr(Code);
            I := I + 6;
          end
          else
          begin
            OutStr := OutStr + NextCh;
            I := I + 2;
          end;
        end
        else
        begin
          OutStr := OutStr + NextCh;
          I := I + 2;
        end;
      end
      else
      begin
        OutStr := OutStr + NextCh;
        I := I + 2;
      end;
    end
    else if Ch = '"' then
    begin
      NextPos := I + 1;
      Result := True;
      Exit;
    end
    else
    begin
      OutStr := OutStr + Ch;
      I := I + 1;
    end;
  end;
end;

function ExtractJsonStringValue(const Content, KeyName: String): String;
var
  I, J, Len, AfterTokenPos, AfterValPos: Integer;
  TokenStr, ValStr: String;
begin
  Result := '';
  Len := Length(Content);
  I := 1;

  while I <= Len do
  begin
    if Content[I] = '"' then
    begin
      if not ReadJsonStringLiteral(Content, I, TokenStr, AfterTokenPos) then
        Exit;

      J := AfterTokenPos;
      while (J <= Len) and ((Content[J] = ' ') or (Content[J] = #9) or (Content[J] = #13) or (Content[J] = #10)) do
        J := J + 1;

      if (J <= Len) and (Content[J] = ':') then
      begin
        J := J + 1;
        while (J <= Len) and ((Content[J] = ' ') or (Content[J] = #9) or (Content[J] = #13) or (Content[J] = #10)) do
          J := J + 1;

        if TokenStr = KeyName then
        begin
          if (J <= Len) and (Content[J] = '"') then
          begin
            if ReadJsonStringLiteral(Content, J, ValStr, AfterValPos) then
              Result := ValStr;
          end;
          Exit;
        end;

        I := J;
      end
      else
      begin
        I := AfterTokenPos;
      end;
    end
    else
    begin
      I := I + 1;
    end;
  end;
end;

function ReadSharedPrefString(const PrimaryKey, FallbackKey: String): String;
var
  Paths: array[0..1] of String;
  RawBytes: AnsiString;
  Text, Candidate: String;
  I: Integer;
begin
  Result := '';
  Paths[0] := ExpandConstant('{userappdata}\com.utae\utae\shared_preferences.json');
  Paths[1] := ExpandConstant('{localappdata}\com.utae\utae\shared_preferences.json');

  for I := 0 to 1 do
  begin
    if FileExists(Paths[I]) and LoadStringFromFile(Paths[I], RawBytes) then
    begin
      Text := Utf8Decode(RawBytes);
      Candidate := ExtractJsonStringValue(Text, PrimaryKey);
      if (Candidate = '') and (FallbackKey <> '') then
        Candidate := ExtractJsonStringValue(Text, FallbackKey);
      Candidate := NormalizeLocalPath(Candidate);
      if Candidate <> '' then
      begin
        Result := Candidate;
        Exit;
      end;
    end;
  end;
end;

function DetectSavedUtaeDataDir(): String;
begin
  Result := ReadSharedPrefString('flutter.utae_external_data_dir', 'utae_external_data_dir');
end;

function IsProtectedSystemTree(const Dir: String): Boolean;
var
  ProtectedTrees: array[0..7] of String;
  NormDir: String;
  I: Integer;
begin
  Result := False;
  NormDir := NormalizeLocalPath(Dir);
  if NormDir = '' then
  begin
    Result := True;
    Exit;
  end;

  // 整棵目录树严格禁止
  ProtectedTrees[0] := ExpandConstant('{win}');
  ProtectedTrees[1] := ExpandConstant('{sys}');
  ProtectedTrees[2] := ExpandConstant('{app}');
  ProtectedTrees[3] := ExpandConstant('{userappdata}');
  ProtectedTrees[4] := ExpandConstant('{localappdata}');
  ProtectedTrees[5] := ExpandConstant('{commonappdata}');
  ProtectedTrees[6] := ExpandConstant('{commonpf}');
  ProtectedTrees[7] := ExpandConstant('{userpf}');

  for I := 0 to 7 do
  begin
    if IsPathEqualOrUnder(NormDir, ProtectedTrees[I]) then
    begin
      Result := True;
      Exit;
    end;
  end;
end;

function IsUserSharedRootDir(const Dir: String): Boolean;
var
  SharedRoots: array[0..4] of String;
  NormDir, NormRoot: String;
  I: Integer;
begin
  Result := False;
  NormDir := NormalizeLocalPath(Dir);
  if NormDir = '' then
    Exit;

  SharedRoots[0] := ExpandConstant('{userdesktop}');
  SharedRoots[1] := ExpandConstant('{userdocs}');
  SharedRoots[2] := ExpandConstant('{commondesktop}');
  SharedRoots[3] := ExpandConstant('{commondocs}');
  SharedRoots[4] := ExpandConstant('{%USERPROFILE|}');

  for I := 0 to 4 do
  begin
    NormRoot := NormalizeLocalPath(SharedRoots[I]);
    if (NormRoot <> '') and (CompareText(NormDir, NormRoot) = 0) then
    begin
      Result := True;
      Exit;
    end;
  end;
end;

function IsProtectedSystemOrUserTree(const Dir: String): Boolean;
begin
  Result := IsProtectedSystemTree(Dir) or IsUserSharedRootDir(Dir);
end;

function IsCriticalSystemDir(const Dir: String): Boolean;
var
  HardBlockedTrees: array[0..1] of String;
  ProgramTrees: array[0..1] of String;
  BlockedRoots: array[0..8] of String;
  NormDir, NormRoot, AppDir, LocalVenvDir: String;
  I: Integer;
begin
  Result := False;
  NormDir := NormalizeLocalPath(Dir);
  if NormDir = '' then
  begin
    Result := True;
    Exit;
  end;

  HardBlockedTrees[0] := ExpandConstant('{win}');
  HardBlockedTrees[1] := ExpandConstant('{sys}');

  for I := 0 to 1 do
  begin
    if IsPathEqualOrUnder(NormDir, HardBlockedTrees[I]) then
    begin
      Result := True;
      Exit;
    end;
  end;

  // 允许在卸载阶段精准清理安装目录内置的 {app}\engine\.venv（即使 {app} 位于 Program Files 或 LocalAppData\Programs 下）
  AppDir := NormalizeLocalPath(ExpandConstant('{app}'));
  LocalVenvDir := NormalizeLocalPath(AddBackslash(AppDir) + 'engine\.venv');
  if IsAbsoluteLocalDir(AppDir) and
     (CompareText(AppDir, NormalizeLocalPath(ExpandConstant('{commonpf}'))) <> 0) and
     (CompareText(AppDir, NormalizeLocalPath(ExpandConstant('{userpf}'))) <> 0) and
     IsPathEqualOrUnder(NormDir, LocalVenvDir) then
  begin
    Result := False;
    Exit;
  end;

  ProgramTrees[0] := ExpandConstant('{commonpf}');
  ProgramTrees[1] := ExpandConstant('{userpf}');

  for I := 0 to 1 do
  begin
    if IsPathEqualOrUnder(NormDir, ProgramTrees[I]) then
    begin
      Result := True;
      Exit;
    end;
  end;

  BlockedRoots[0] := ExpandConstant('{app}');
  BlockedRoots[1] := ExpandConstant('{userappdata}');
  BlockedRoots[2] := ExpandConstant('{localappdata}');
  BlockedRoots[3] := ExpandConstant('{commonappdata}');
  BlockedRoots[4] := ExpandConstant('{userdesktop}');
  BlockedRoots[5] := ExpandConstant('{userdocs}');
  BlockedRoots[6] := ExpandConstant('{commondesktop}');
  BlockedRoots[7] := ExpandConstant('{commondocs}');
  BlockedRoots[8] := ExpandConstant('{%USERPROFILE|}');

  for I := 0 to 8 do
  begin
    NormRoot := NormalizeLocalPath(BlockedRoots[I]);
    if (NormRoot <> '') and (CompareText(NormDir, NormRoot) = 0) then
    begin
      Result := True;
      Exit;
    end;
  end;
end;

function IsSafeUtaeDataDir(const RawDir: String): Boolean;
var
  Dir, BaseDir: String;
begin
  Result := False;
  Dir := NormalizeLocalPath(RawDir);

  // 锁 1：拒绝空串、盘符根目录、相对路径及 UNC 网络路径
  if not IsAbsoluteLocalDir(Dir) then
    Exit;

  // 锁 2：目录必须真实存在且绝非符号链接 / Junction
  if (not DirExists(Dir)) or IsReparsePoint(Dir) then
    Exit;

  // 锁 3：仅禁止整棵系统目录、AppData、Program Files 及安装目录树（放行 Documents/Desktop/USERPROFILE 容器本身，由锁 5 分级强校验）
  if IsProtectedSystemTree(Dir) then
    Exit;

  // 锁 4：同时拦截 .git 目录与 .git 文件（子模块/worktree）
  if ContainsGitMarker(Dir) then
    Exit;

  BaseDir := AddBackslash(Dir);

  // 锁 5：按是否为用户共享根目录实行分级强校验，绝对防止误删无关文件夹
  if IsUserSharedRootDir(Dir) then
  begin
    if FileExists(BaseDir + 'library_index.json') or
       FileExists(BaseDir + 'config.json') or
       (DirExists(BaseDir + 'songs') and DirExists(BaseDir + 'user_data')) or
       FileExists(BaseDir + 'runtime\.venv\pyvenv.cfg') then
      Result := True;
  end
  else
  begin
    if FileExists(BaseDir + 'library_index.json') or
       FileExists(BaseDir + 'config.json') or
       DirExists(BaseDir + 'songs') or
       DirExists(BaseDir + 'user_data') or
       DirExists(BaseDir + 'models') or
       DirExists(BaseDir + 'runtime') then
      Result := True;
  end;
end;

function IsSafeUtaeRuntimeSubDir(const Dir: String; StrictCheck: Boolean): Boolean;
var
  NormDir, BaseDir: String;
begin
  Result := False;
  NormDir := NormalizeLocalPath(Dir);

  if not IsAbsoluteLocalDir(NormDir) then
    Exit;
  if (not DirExists(NormDir)) or IsReparsePoint(NormDir) then
    Exit;
  if ContainsGitMarker(NormDir) then
    Exit;

  if StrictCheck then
  begin
    BaseDir := AddBackslash(NormDir);
    if not (FileExists(BaseDir + '.venv\pyvenv.cfg') or
            DirExists(BaseDir + 'uv_cache') or
            DirExists(BaseDir + 'python')) then
      Exit;
  end;

  Result := True;
end;

function IsSafeVenvDir(const RawDir: String): Boolean;
var
  Dir, BaseDir: String;
begin
  Result := False;
  Dir := NormalizeLocalPath(RawDir);

  if not IsAbsoluteLocalDir(Dir) then
    Exit;
  if (not DirExists(Dir)) or IsReparsePoint(Dir) then
    Exit;
  if CompareText(ExtractFileName(Dir), '.venv') <> 0 then
    Exit;

  // 排除安装目录内部（{app}\engine\.venv 已单独列出，避免重复）
  if IsPathEqualOrUnder(Dir, ExpandConstant('{app}')) then
    Exit;

  // 禁止系统目录与敏感用户根目录
  if IsProtectedSystemOrUserTree(Dir) then
    Exit;

  BaseDir := AddBackslash(Dir);
  if not FileExists(BaseDir + 'pyvenv.cfg') then
    Exit;
  if ContainsGitMarker(Dir) then
    Exit;

  Result := True;
end;

procedure PrepareUninstallCleanupTargets();
var
  HasSafeDataDir: Boolean;
  BaseDataDir, Candidate, PyPath, LowerPy, Marker, CandidateVenv, ParentDir: String;
  OllamaEnvVal, NormOllamaEnv, ExpectedModelsDir: String;
  Idx: Integer;
begin
  CachedUtaeDataDir := '';
  CachedDataRuntimeDir := '';
  CachedExternalVenvDir := '';
  CachedCustomEnvRoot := '';
  CachedUvCacheDir := '';
  CachedUvPythonDir := '';
  CachedOllamaModelsEnv := '';

  // 1. 外置数据目录（若未记录自定义路径，则兜底检查 {userdocs}\Utae_Data）
  CachedUtaeDataDir := DetectSavedUtaeDataDir();
  if CachedUtaeDataDir = '' then
  begin
    Candidate := NormalizeLocalPath(ExpandConstant('{userdocs}\Utae_Data'));
    if IsSafeUtaeDataDir(Candidate) then
      CachedUtaeDataDir := Candidate;
  end;
  HasSafeDataDir := (CachedUtaeDataDir <> '') and IsSafeUtaeDataDir(CachedUtaeDataDir);
  if HasSafeDataDir then
    BaseDataDir := AddBackslash(CachedUtaeDataDir)
  else
    BaseDataDir := '';

  // 2. <Utae_Data>\runtime
  if HasSafeDataDir then
  begin
    Candidate := NormalizeLocalPath(BaseDataDir + 'runtime');
    if IsSafeUtaeRuntimeSubDir(Candidate, IsUserSharedRootDir(CachedUtaeDataDir)) then
      CachedDataRuntimeDir := Candidate;
  end;

  // 3. 自定义外部 Python 环境（来自 flutter.utae_engine_python_override）
  PyPath := ReadSharedPrefString('flutter.utae_engine_python_override', 'utae_engine_python_override');
  if PyPath <> '' then
  begin
    LowerPy := Lowercase(PyPath);
    Marker := '\.venv\scripts\python.exe';
    Idx := Pos(Marker, LowerPy);
    if (Idx > 0) and ((Idx + Length(Marker) - 1) = Length(LowerPy)) then
    begin
      CandidateVenv := NormalizeLocalPath(Copy(PyPath, 1, Idx + Length('\.venv') - 1));
      if IsSafeVenvDir(CandidateVenv) and
         ((CachedDataRuntimeDir = '') or (not IsPathEqualOrUnder(CandidateVenv, CachedDataRuntimeDir))) then
      begin
        CachedExternalVenvDir := CandidateVenv;
        ParentDir := NormalizeLocalPath(ExtractFileDir(CandidateVenv));
        if IsAbsoluteLocalDir(ParentDir) and
           DirExists(ParentDir) and
           (not IsReparsePoint(ParentDir)) and
           (not IsProtectedSystemOrUserTree(ParentDir)) and
           (not ContainsGitMarker(ParentDir)) and
           (not IsPathEqualOrUnder(ParentDir, ExpandConstant('{app}'))) and
           ((not HasSafeDataDir) or (CompareText(ParentDir, CachedUtaeDataDir) <> 0)) then
        begin
          if (DirExists(AddBackslash(ParentDir) + 'python') and (not IsReparsePoint(AddBackslash(ParentDir) + 'python'))) or
             (DirExists(AddBackslash(ParentDir) + 'uv_cache') and (not IsReparsePoint(AddBackslash(ParentDir) + 'uv_cache'))) then
            CachedCustomEnvRoot := ParentDir;
        end;
      end;
    end;
  end;

  // 4. 共用组件：全局 uv 下载缓存
  Candidate := NormalizeLocalPath(ExpandConstant('{localappdata}\uv\cache'));
  if (Candidate <> '') and DirExists(Candidate) and (not IsReparsePoint(Candidate)) then
    CachedUvCacheDir := Candidate;

  // 5. 共用组件：全局 uv 托管的独立 Python
  Candidate := NormalizeLocalPath(ExpandConstant('{userappdata}\uv\python'));
  if (Candidate <> '') and DirExists(Candidate) and (not IsReparsePoint(Candidate)) then
    CachedUvPythonDir := Candidate;

  // 6. 共用组件：仅当 OLLAMA_MODELS 明确指向 <Utae_Data>\models 或其子目录时才记录
  if HasSafeDataDir and RegQueryStringValue(HKCU, 'Environment', 'OLLAMA_MODELS', OllamaEnvVal) then
  begin
    NormOllamaEnv := NormalizeLocalPath(OllamaEnvVal);
    ExpectedModelsDir := NormalizeLocalPath(BaseDataDir + 'models');
    if (NormOllamaEnv <> '') and IsPathEqualOrUnder(NormOllamaEnv, ExpectedModelsDir) then
      CachedOllamaModelsEnv := NormOllamaEnv;
  end;
end;

procedure ResetAllCleanupOptions();
begin
  OptCleanPrefs := False;
  OptCleanFirewall := False;
  OptCleanLocalVenv := False;
  OptCleanExternalRuntime := False;
  OptCleanModels := False;
  OptCleanSongsAndConfig := False;
  OptCleanUserData := False;
  OptCleanUvCache := False;
  OptCleanUvPython := False;
  OptCleanOllamaEnv := False;
end;

function AddCleanupCheckItem(const Caption: String; Checked, IsShared: Boolean): Integer;
var
  CurLen: Integer;
begin
  Result := UninstallCheckList.AddCheckBox(Caption, '', 0, Checked, True, False, False, nil);
  CurLen := GetArrayLength(ItemIsShared);
  if Result >= CurLen then
    SetArrayLength(ItemIsShared, Result + 1);
  ItemIsShared[Result] := IsShared;
end;

procedure OnSelectUtaeOnlyClick(Sender: TObject);
var
  I, SharedLen: Integer;
begin
  if UninstallCheckList = nil then
    Exit;
  SharedLen := GetArrayLength(ItemIsShared);
  for I := 0 to UninstallCheckList.Items.Count - 1 do
  begin
    if (I < SharedLen) and (not ItemIsShared[I]) then
      UninstallCheckList.Checked[I] := True;
  end;
end;

procedure OnSelectNoneClick(Sender: TObject);
var
  I: Integer;
begin
  if UninstallCheckList = nil then
    Exit;
  for I := 0 to UninstallCheckList.Items.Count - 1 do
    UninstallCheckList.Checked[I] := False;
end;

procedure ShowUninstallOptionsDialog();
var
  Form: TSetupForm;
  HeaderLabel, NoteLabel: TNewStaticText;
  BtnSelectUtaeOnly, BtnSelectNone, BtnKeepAll, BtnConfirm: TNewButton;
  IdxPrefs, IdxFirewall, IdxLocalVenv, IdxExternalRuntime: Integer;
  IdxModels, IdxSongsAndConfig, IdxUserData: Integer;
  IdxUvCache, IdxUvPython, IdxOllamaEnv: Integer;
  HasSafeDataDir: Boolean;
  BaseDataDir, LocalVenvDir, RuntimeDesc: String;
begin
  ResetAllCleanupOptions();
  SetArrayLength(ItemIsShared, 0);

  IdxPrefs := -1;
  IdxFirewall := -1;
  IdxLocalVenv := -1;
  IdxExternalRuntime := -1;
  IdxModels := -1;
  IdxSongsAndConfig := -1;
  IdxUserData := -1;
  IdxUvCache := -1;
  IdxUvPython := -1;
  IdxOllamaEnv := -1;

  HasSafeDataDir := (CachedUtaeDataDir <> '') and IsSafeUtaeDataDir(CachedUtaeDataDir);
  if HasSafeDataDir then
    BaseDataDir := AddBackslash(CachedUtaeDataDir)
  else
    BaseDataDir := '';
  LocalVenvDir := ExpandConstant('{app}\engine\.venv');

#if VER >= 0x06060000
  Form := CreateCustomForm(680, 480, False, False);
#else
  Form := CreateCustomForm;
#endif
  try
#if VER < 0x06060000
    Form.ClientWidth := ScaleX(680);
    Form.ClientHeight := ScaleY(480);
#endif
    Form.BorderStyle := bsDialog;
    Form.Position := poScreenCenter;
    Form.Caption := 'Utae 卸载清理选项';

    HeaderLabel := TNewStaticText.Create(Form);
    HeaderLabel.Parent := Form;
    HeaderLabel.Left := ScaleX(16);
    HeaderLabel.Top := ScaleY(12);
    HeaderLabel.Width := ScaleX(648);
    HeaderLabel.Height := ScaleY(36);
    HeaderLabel.AutoSize := False;
    HeaderLabel.WordWrap := True;
    HeaderLabel.Caption := '程序本体将被正常卸载；其余数据、模型与可能和其他 AI 共用的环境均可自由勾选，绝不误删任何无关文件。';

    UninstallCheckList := TNewCheckListBox.Create(Form);
    UninstallCheckList.Parent := Form;
    UninstallCheckList.Left := ScaleX(16);
    UninstallCheckList.Top := ScaleY(52);
    UninstallCheckList.Width := ScaleX(648);
    UninstallCheckList.Height := ScaleY(304);
    UninstallCheckList.Flat := True;

    // ===== 【Utae 专属组件】 =====
    // 1. Utae 软件偏好设置、本地缓存与临时文件（默认勾）
    IdxPrefs := AddCleanupCheckItem(
      'Utae 软件偏好设置、本地缓存与临时文件（%APPDATA%\com.utae、%LOCALAPPDATA%\com.utae、%TEMP%\utae_*）',
      True, False);

    // 2. Windows 局域网同步防火墙放行规则（默认勾）
    IdxFirewall := AddCleanupCheckItem(
      'Windows 局域网同步防火墙放行规则（Utae LAN Sync，仅删当前安装路径规则）',
      True, False);

    // 3. 软件安装目录内置制歌环境（存在时显示，默认勾）
    if DirExists(LocalVenvDir) and (not IsReparsePoint(LocalVenvDir)) then
      IdxLocalVenv := AddCleanupCheckItem(
        '软件安装目录内置制歌环境（' + LocalVenvDir + '）',
        True, False);

    // 4. 外置制歌运行环境（<Utae_Data>\runtime 及自定义独立环境，存在时显示，默认不勾）
    if (CachedDataRuntimeDir <> '') or (CachedExternalVenvDir <> '') then
    begin
      if (CachedDataRuntimeDir <> '') and (CachedExternalVenvDir <> '') then
        RuntimeDesc := CachedDataRuntimeDir + ' 及 ' + CachedExternalVenvDir
      else if CachedDataRuntimeDir <> '' then
        RuntimeDesc := CachedDataRuntimeDir
      else
        RuntimeDesc := CachedExternalVenvDir;
      IdxExternalRuntime := AddCleanupCheckItem(
        '外置制歌运行环境（含 .venv / 独立 Python / uv 缓存）：' + RuntimeDesc,
        False, False);
    end;

    // 5. 已下载的 AI 模型缓存（存在时显示，默认不勾）
    if HasSafeDataDir and DirExists(BaseDataDir + 'models') and (not IsReparsePoint(BaseDataDir + 'models')) then
      IdxModels := AddCleanupCheckItem(
        '已下载的 AI 模型缓存（含 Demucs / Whisper / HuggingFace / Torch / Ollama 外置模型 / TTS）：' + BaseDataDir + 'models',
        False, False);

    // 6. 已制作的歌曲库与引擎配置（存在时显示，默认不勾）
    if HasSafeDataDir and
       (DirExists(BaseDataDir + 'songs') or
        FileExists(BaseDataDir + 'library_index.json') or
        FileExists(BaseDataDir + 'config.json')) then
      IdxSongsAndConfig := AddCleanupCheckItem(
        '已制作的歌曲库与引擎配置（' + BaseDataDir + 'songs、config.json）',
        False, False);

    // 7. 个人练唱笔记与生词本（存在时显示，默认不勾）
    if HasSafeDataDir and DirExists(BaseDataDir + 'user_data') and (not IsReparsePoint(BaseDataDir + 'user_data')) then
      IdxUserData := AddCleanupCheckItem(
        '个人练唱笔记与生词本（' + BaseDataDir + 'user_data）',
        False, False);

    // ===== 【可能与其他 AI / Python 工具共用 — 默认绝不勾选、不响应一键全选】 =====
    // 8. 全局 uv 下载缓存
    if CachedUvCacheDir <> '' then
      IdxUvCache := AddCleanupCheckItem(
        '【共用组件·谨慎】全局 uv 下载缓存（%LOCALAPPDATA%\uv\cache，可能与其他 AI/Python 工具共用）',
        False, True);

    // 9. 全局 uv 托管的独立 Python
    if CachedUvPythonDir <> '' then
      IdxUvPython := AddCleanupCheckItem(
        '【共用组件·谨慎】全局 uv 托管的独立 Python（%APPDATA%\uv\python，可能与其他 AI/Python 工具共用）',
        False, True);

    // 10. Utae 写入的 OLLAMA_MODELS 环境变量（仅当指向 Utae 模型目录时显示）
    if CachedOllamaModelsEnv <> '' then
      IdxOllamaEnv := AddCleanupCheckItem(
        '【共用组件·谨慎】清理 Utae 写入的 OLLAMA_MODELS 环境变量（不卸载 Ollama 本体，当前指向：' + CachedOllamaModelsEnv + '）',
        False, True);

    NoteLabel := TNewStaticText.Create(Form);
    NoteLabel.Parent := Form;
    NoteLabel.Left := ScaleX(16);
    NoteLabel.Top := ScaleY(364);
    NoteLabel.Width := ScaleX(648);
    NoteLabel.Height := ScaleY(48);
    NoteLabel.AutoSize := False;
    NoteLabel.WordWrap := True;
    NoteLabel.Caption := '提示：带【共用组件·谨慎】标记的项目不会随“全选 Utae 专属”自动勾选，如需清理请手动勾选。未勾选的项目将完整保留。';

    BtnSelectUtaeOnly := TNewButton.Create(Form);
    BtnSelectUtaeOnly.Parent := Form;
    BtnSelectUtaeOnly.Left := ScaleX(16);
    BtnSelectUtaeOnly.Top := ScaleY(428);
    BtnSelectUtaeOnly.Width := ScaleX(124);
    BtnSelectUtaeOnly.Height := ScaleY(28);
    BtnSelectUtaeOnly.Caption := '全选 Utae 专属';
    BtnSelectUtaeOnly.OnClick := @OnSelectUtaeOnlyClick;

    BtnSelectNone := TNewButton.Create(Form);
    BtnSelectNone.Parent := Form;
    BtnSelectNone.Left := ScaleX(148);
    BtnSelectNone.Top := ScaleY(428);
    BtnSelectNone.Width := ScaleX(180);
    BtnSelectNone.Height := ScaleY(28);
    BtnSelectNone.Caption := '全部取消（仅卸载程序本体）';
    BtnSelectNone.OnClick := @OnSelectNoneClick;

    BtnKeepAll := TNewButton.Create(Form);
    BtnKeepAll.Parent := Form;
    BtnKeepAll.Left := ScaleX(380);
    BtnKeepAll.Top := ScaleY(428);
    BtnKeepAll.Width := ScaleX(144);
    BtnKeepAll.Height := ScaleY(28);
    BtnKeepAll.Caption := '全部保留，仅卸载程序';
    BtnKeepAll.ModalResult := mrCancel;
    BtnKeepAll.Cancel := True;

    BtnConfirm := TNewButton.Create(Form);
    BtnConfirm.Parent := Form;
    BtnConfirm.Left := ScaleX(532);
    BtnConfirm.Top := ScaleY(428);
    BtnConfirm.Width := ScaleX(132);
    BtnConfirm.Height := ScaleY(28);
    BtnConfirm.Caption := '确认并继续卸载';
    BtnConfirm.ModalResult := mrOk;
    BtnConfirm.Default := True;

    if Form.ShowModal = mrOk then
    begin
      if IdxPrefs >= 0 then
        OptCleanPrefs := UninstallCheckList.Checked[IdxPrefs];
      if IdxFirewall >= 0 then
        OptCleanFirewall := UninstallCheckList.Checked[IdxFirewall];
      if IdxLocalVenv >= 0 then
        OptCleanLocalVenv := UninstallCheckList.Checked[IdxLocalVenv];
      if IdxExternalRuntime >= 0 then
        OptCleanExternalRuntime := UninstallCheckList.Checked[IdxExternalRuntime];
      if IdxModels >= 0 then
        OptCleanModels := UninstallCheckList.Checked[IdxModels];
      if IdxSongsAndConfig >= 0 then
        OptCleanSongsAndConfig := UninstallCheckList.Checked[IdxSongsAndConfig];
      if IdxUserData >= 0 then
        OptCleanUserData := UninstallCheckList.Checked[IdxUserData];
      if IdxUvCache >= 0 then
        OptCleanUvCache := UninstallCheckList.Checked[IdxUvCache];
      if IdxUvPython >= 0 then
        OptCleanUvPython := UninstallCheckList.Checked[IdxUvPython];
      if IdxOllamaEnv >= 0 then
        OptCleanOllamaEnv := UninstallCheckList.Checked[IdxOllamaEnv];
    end
    else
    begin
      ResetAllCleanupOptions();
    end;
  finally
    UninstallCheckList := nil;
    SetArrayLength(ItemIsShared, 0);
    Form.Free;
  end;
end;

procedure SafeDeleteDirRecursive(const Dir: String);
var
  BaseDir, FullPath: String;
  FindRec: TFindRec;
begin
  BaseDir := AddBackslash(Dir);
  if FindFirst(BaseDir + '*', FindRec) then
  begin
    try
      repeat
        if (FindRec.Name <> '.') and (FindRec.Name <> '..') then
        begin
          FullPath := BaseDir + FindRec.Name;
          if (FindRec.Attributes and FILE_ATTRIBUTE_DIRECTORY) <> 0 then
          begin
            // 若子目录为软链接 / Junction，绝不递归进入目标，仅摘除联接本身
            if IsReparsePoint(FullPath) then
              RemoveDir(FullPath)
            else
              SafeDeleteDirRecursive(FullPath);
          end
          else
          begin
            if not DeleteFile(FullPath) then
            begin
              SetFileAttributesW(FullPath, $80);
              DeleteFile(FullPath);
            end;
          end;
        end;
      until not FindNext(FindRec);
    finally
      FindClose(FindRec);
    end;
  end;
  RemoveDir(Dir);
end;

procedure SafeDeleteDir(const DirPath: String);
var
  NormDir: String;
begin
  NormDir := NormalizeLocalPath(DirPath);
  if not IsAbsoluteLocalDir(NormDir) then
    Exit;
  if (not DirExists(NormDir)) or IsReparsePoint(NormDir) then
    Exit;
  if ContainsGitMarker(NormDir) then
    Exit;
  if IsCriticalSystemDir(NormDir) then
    Exit;

  SafeDeleteDirRecursive(NormDir);
end;

procedure SafeDeleteFile(const FilePath: String);
var
  NormFile: String;
begin
  NormFile := NormalizeLocalPath(FilePath);
  if (NormFile <> '') and FileExists(NormFile) and (not IsReparsePoint(NormFile)) then
  begin
    if not DeleteFile(NormFile) then
    begin
      SetFileAttributesW(NormFile, $80);
      DeleteFile(NormFile);
    end;
  end;
end;

procedure CleanUserTempUtaeEntries();
var
  TempDir, BaseTemp, FullPath: String;
  FindRec: TFindRec;
begin
  TempDir := NormalizeLocalPath(GetEnv('TEMP'));
  if TempDir = '' then
    TempDir := NormalizeLocalPath(GetEnv('TMP'));
  if (TempDir = '') or (not DirExists(TempDir)) or IsReparsePoint(TempDir) then
    Exit;

  BaseTemp := AddBackslash(TempDir);
  if FindFirst(BaseTemp + 'utae_*', FindRec) then
  begin
    try
      repeat
        if (FindRec.Name <> '.') and (FindRec.Name <> '..') then
        begin
          FullPath := BaseTemp + FindRec.Name;
          if not IsReparsePoint(FullPath) then
          begin
            if (FindRec.Attributes and FILE_ATTRIBUTE_DIRECTORY) <> 0 then
              SafeDeleteDir(FullPath)
            else
              SafeDeleteFile(FullPath);
          end;
        end;
      until not FindNext(FindRec);
    finally
      FindClose(FindRec);
    end;
  end;
end;

procedure RemoveScopedFirewallRule();
var
  ExePath, NetshParams: String;
  ResultCode: Integer;
begin
  ExePath := ExpandConstant('{app}\utae.exe');
  NetshParams := 'advfirewall firewall delete rule name="Utae LAN Sync" program="' + ExePath + '"';

  if IsAdmin() or UninstallSilent then
  begin
    Exec(ExpandConstant('{sys}\netsh.exe'), NetshParams, '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
  end
  else
  begin
    ShellExec('runas', ExpandConstant('{sys}\netsh.exe'), NetshParams, '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
  end;
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  DataDirSafe: Boolean;
  BaseDataDir, ExpectedUvCache, ExpectedUvPython, CurrentOllamaEnv: String;
begin
  if CurUninstallStep = usUninstall then
  begin
    PrepareUninstallCleanupTargets();

    if UninstallSilent then
    begin
      ResetAllCleanupOptions();
      OptCleanLocalVenv := True;
    end
    else
    begin
      ShowUninstallOptionsDialog();
    end;
  end
  else if CurUninstallStep = usPostUninstall then
  begin
    // 1. Utae 软件偏好设置、本地缓存与临时文件
    if OptCleanPrefs then
    begin
      SafeDeleteDir(ExpandConstant('{userappdata}\com.utae\utae'));
      RemoveDir(ExpandConstant('{userappdata}\com.utae'));
      SafeDeleteDir(ExpandConstant('{localappdata}\com.utae\utae'));
      RemoveDir(ExpandConstant('{localappdata}\com.utae'));
      CleanUserTempUtaeEntries();
    end;

    // 2. 按安装路径精准删除 Windows 防火墙规则
    if OptCleanFirewall then
      RemoveScopedFirewallRule();

    // 3. 软件安装目录内置制歌环境（{app}\engine\.venv）
    if OptCleanLocalVenv then
      SafeDeleteDir(ExpandConstant('{app}\engine\.venv'));

    // 4-7. 外置 Utae_Data 及外置运行环境分项清理（删除前先做二次安全校验）
    DataDirSafe := (CachedUtaeDataDir <> '') and IsSafeUtaeDataDir(CachedUtaeDataDir);
    if DataDirSafe then
      BaseDataDir := AddBackslash(CachedUtaeDataDir)
    else
      BaseDataDir := '';

    // 4. 外置制歌运行环境（<Utae_Data>\runtime 及自定义独立环境白名单子目录）
    if OptCleanExternalRuntime then
    begin
      if DataDirSafe and
         (CachedDataRuntimeDir <> '') and
         (CompareText(CachedDataRuntimeDir, NormalizeLocalPath(BaseDataDir + 'runtime')) = 0) and
         IsSafeUtaeRuntimeSubDir(CachedDataRuntimeDir, IsUserSharedRootDir(CachedUtaeDataDir)) then
        SafeDeleteDir(CachedDataRuntimeDir);

      if (CachedExternalVenvDir <> '') and IsSafeVenvDir(CachedExternalVenvDir) then
      begin
        SafeDeleteDir(CachedExternalVenvDir);
        // 严禁整目录删除自定义根目录，仅删白名单 python / uv_cache 子目录
        if (CachedCustomEnvRoot <> '') and
           IsAbsoluteLocalDir(CachedCustomEnvRoot) and
           DirExists(CachedCustomEnvRoot) and
           (not IsReparsePoint(CachedCustomEnvRoot)) and
           (not IsProtectedSystemOrUserTree(CachedCustomEnvRoot)) and
           (not ContainsGitMarker(CachedCustomEnvRoot)) then
        begin
          SafeDeleteDir(AddBackslash(CachedCustomEnvRoot) + 'python');
          SafeDeleteDir(AddBackslash(CachedCustomEnvRoot) + 'uv_cache');
        end;
      end;
    end;

    // 5-7. 外置 Utae_Data 白名单分项清理
    if DataDirSafe then
    begin
      if OptCleanModels then
        SafeDeleteDir(BaseDataDir + 'models');

      if OptCleanSongsAndConfig then
      begin
        SafeDeleteDir(BaseDataDir + 'songs');
        SafeDeleteFile(BaseDataDir + 'library_index.json');
        SafeDeleteFile(BaseDataDir + 'library_index.json.tmp');
        SafeDeleteFile(BaseDataDir + 'config.json');
        SafeDeleteFile(BaseDataDir + 'config.json.tmp');
      end;

      if OptCleanUserData then
        SafeDeleteDir(BaseDataDir + 'user_data');

      // 仅当文件夹名确为 Utae_Data、绝非用户共享根目录且已完全为空时才移除空壳，绝不误删用户额外放入的文件
      if (CompareText(ExtractFileName(CachedUtaeDataDir), 'Utae_Data') = 0) and
         (not IsUserSharedRootDir(CachedUtaeDataDir)) and
         DirExists(CachedUtaeDataDir) and
         (not IsReparsePoint(CachedUtaeDataDir)) then
        RemoveDir(CachedUtaeDataDir);
    end;

    // 8. 共用组件：全局 uv 下载缓存
    ExpectedUvCache := NormalizeLocalPath(ExpandConstant('{localappdata}\uv\cache'));
    if OptCleanUvCache and
       (CachedUvCacheDir <> '') and
       (CompareText(CachedUvCacheDir, ExpectedUvCache) = 0) then
      SafeDeleteDir(CachedUvCacheDir);

    // 9. 共用组件：全局 uv 托管的独立 Python
    ExpectedUvPython := NormalizeLocalPath(ExpandConstant('{userappdata}\uv\python'));
    if OptCleanUvPython and
       (CachedUvPythonDir <> '') and
       (CompareText(CachedUvPythonDir, ExpectedUvPython) = 0) then
      SafeDeleteDir(CachedUvPythonDir);

    // 10. 共用组件：仅当 OLLAMA_MODELS 仍指向 <Utae_Data>\models 或其子目录时才删除环境变量
    if OptCleanOllamaEnv and DataDirSafe then
    begin
      if RegQueryStringValue(HKCU, 'Environment', 'OLLAMA_MODELS', CurrentOllamaEnv) then
      begin
        CurrentOllamaEnv := NormalizeLocalPath(CurrentOllamaEnv);
        if (CurrentOllamaEnv <> '') and
           IsPathEqualOrUnder(CurrentOllamaEnv, NormalizeLocalPath(BaseDataDir + 'models')) then
          RegDeleteValue(HKCU, 'Environment', 'OLLAMA_MODELS');
      end;
    end;

    // 11. 清理空的安装目录外壳
    RemoveDir(ExpandConstant('{app}\engine\core'));
    RemoveDir(ExpandConstant('{app}\engine'));
    RemoveDir(ExpandConstant('{app}'));
  end;
end;
