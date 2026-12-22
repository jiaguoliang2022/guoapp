#define ExecutableName Slug + ".exe"

[Setup]
AppId={#AppId}
AppName={#AppName}
AppVersion={#AppVersion}
AppVerName={#AppName} {#AppVersion}
VersionInfoVersion={#NumericVersion}
AppMutex={#AppId}
DefaultDirName={autopf}\{#AppId}
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=dialog
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0
SetupIconFile=..\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\{#ExecutableName}
UninstallDisplayName={#AppName}
OutputDir={#OutputDir}
OutputBaseFilename={#OutputBaseName}
Compression=lzma2/ultra64
SolidCompression=yes
WizardStyle=modern

[Languages]
Name: "chinesesimplified"; MessagesFile: "ChineseSimplified.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"

[Dirs]
Name: "{app}"; Flags: uninsalwaysuninstall

[InstallDelete]
Type: files; Name: "{app}\hongguojian.exe"
Type: files; Name: "{app}\zhenguojian.exe"
; 308: 覆盖安装先整删旧 python-runtime 再装新版。残留包外文件/
; 混版 dll/被隔离后剩下的半套运行时是启动即退主因，无条件覆写
; 清不掉包外残留。PrepareToInstall 已先杀该目录子进程释放锁，
; InstallDelete 在文件安装前执行，顺序成立。只删运行时目录，
; 用户数据在 app 目录外不受影响。
Type: filesandordirs; Name: "{app}\python-runtime"

[Files]
Source: "{#SourceDir}\*"; DestDir: "{app}"; Excludes: "\{#BundleExecutable}"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "{#SourceDir}\{#BundleExecutable}"; DestDir: "{app}"; DestName: "{#ExecutableName}"; Flags: ignoreversion

[Icons]
Name: "{autoprograms}\{#AppName}"; Filename: "{app}\{#ExecutableName}"
Name: "{autodesktop}\{#AppName}"; Filename: "{app}\{#ExecutableName}"; Tasks: desktopicon

[Run]
Filename: "{app}\{#ExecutableName}"; Description: "{cm:LaunchProgram,{#StringChange(AppName, '&', '&&')}}"; Flags: nowait postinstall skipifsilent

[Code]

(* 307: 安装/卸载前清理本安装目录 python-runtime 下的子进程。
  旧版 exit 硬退出留下的孤儿 Python 进程锁 dll/标准库文件，
  覆盖安装混版后运行时启动即退。只杀 app 目录\python-runtime\
  目录边界内的进程（前缀含尾随反斜杠防同前缀目录误杀，
  app 目录过短不执行），不碰其它 Python。 *)
procedure KillPythonRuntimeProcesses();
var
  AppDir, Prefix, Params: String;
  ResultCode: Integer;
begin
  AppDir := ExpandConstant('{app}');
  if Length(AppDir) < 4 then
    Exit;
  Prefix := Lowercase(AppDir) + '\python-runtime\';
  StringChange(Prefix, '''', '''''');
  Params := '-NoProfile -ExecutionPolicy Bypass -Command ' +
    '"Get-CimInstance Win32_Process | Where-Object { ' +
    '$_.ExecutablePath -and ' +
    '$_.ExecutablePath.ToLower().StartsWith(''' + Prefix + ''') } | ' +
    'ForEach-Object { Stop-Process -Id $_.ProcessId -Force ' +
    '-ErrorAction SilentlyContinue }"';
  (* 清理失败不阻断安装：Inno 的 CloseApplications 与
    升级助手的子进程清理仍是后备。 *)
  Exec(ExpandConstant('{sys}\WindowsPowerShell\v1.0\powershell.exe'),
    Params, '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
begin
  KillPythonRuntimeProcesses();
  Result := '';
end;

var
  DeleteLocalData: Boolean;

procedure InitializeUninstallProgressForm();
var
  OptionsPage: TNewNotebookPage;
  Prompt, DataNote: TNewStaticText;
  DataCheckBox: TNewCheckBox;
  UninstallButton: TNewButton;
  PageName, PageDescription: String;
  CancelEnabled: Boolean;
  CancelResult: Integer;
begin
  if UninstallSilent then
    Exit;

  OptionsPage := TNewNotebookPage.Create(UninstallProgressForm);
  OptionsPage.Notebook := UninstallProgressForm.InnerNotebook;
  OptionsPage.Parent := UninstallProgressForm.InnerNotebook;
  OptionsPage.Align := alClient;

  Prompt := TNewStaticText.Create(UninstallProgressForm);
  Prompt.Parent := OptionsPage;
  Prompt.Left := UninstallProgressForm.ProgressBar.Left;
  Prompt.Width := UninstallProgressForm.ProgressBar.Width;
  Prompt.WordWrap := True;
  Prompt.Caption := '默认保留本地数据，重新安装后可继续使用。';

  DataCheckBox := TNewCheckBox.Create(UninstallProgressForm);
  DataCheckBox.Parent := OptionsPage;
  DataCheckBox.Top := Prompt.Top + Prompt.Height + ScaleY(16);
  DataCheckBox.Left := Prompt.Left;
  DataCheckBox.Width := Prompt.Width;
  DataCheckBox.Height := ScaleY(22);
  DataCheckBox.Caption := '同时清除本地数据';

  DataNote := TNewStaticText.Create(UninstallProgressForm);
  DataNote.Parent := OptionsPage;
  DataNote.Left := Prompt.Left + ScaleX(18);
  DataNote.Top := DataCheckBox.Top + DataCheckBox.Height + ScaleY(4);
  DataNote.Width := Prompt.Left + Prompt.Width - DataNote.Left;
  DataNote.WordWrap := True;
  DataNote.Caption := '包括设置、追剧、收藏、缓存和默认目录中的下载，清除后无法恢复。';

  UninstallButton := TNewButton.Create(UninstallProgressForm);
  UninstallButton.Parent := UninstallProgressForm;
  UninstallButton.Width := UninstallProgressForm.CancelButton.Width;
  UninstallButton.Height := UninstallProgressForm.CancelButton.Height;
  UninstallButton.Top := UninstallProgressForm.CancelButton.Top;
  UninstallButton.Left := UninstallProgressForm.CancelButton.Left - UninstallButton.Width - ScaleX(10);
  UninstallButton.Caption := '卸载(&U)';
  UninstallButton.ModalResult := mrOk;
  UninstallButton.Default := True;

  PageName := UninstallProgressForm.PageNameLabel.Caption;
  PageDescription := UninstallProgressForm.PageDescriptionLabel.Caption;
  CancelEnabled := UninstallProgressForm.CancelButton.Enabled;
  CancelResult := UninstallProgressForm.CancelButton.ModalResult;

  UninstallProgressForm.PageNameLabel.Caption := '卸载选项';
  UninstallProgressForm.PageDescriptionLabel.Caption := '选择卸载 {#AppName} 时是否保留本地数据。';
  UninstallProgressForm.InnerNotebook.ActivePage := OptionsPage;
  UninstallProgressForm.CancelButton.Enabled := True;
  UninstallProgressForm.CancelButton.ModalResult := mrCancel;
  UninstallButton.TabOrder := 0;

  if UninstallProgressForm.ShowModal() = mrCancel then
    Abort;

  DeleteLocalData := DataCheckBox.Checked;
  UninstallButton.Visible := False;
  UninstallProgressForm.CancelButton.Enabled := CancelEnabled;
  UninstallProgressForm.CancelButton.ModalResult := CancelResult;
  UninstallProgressForm.PageNameLabel.Caption := PageName;
  UninstallProgressForm.PageDescriptionLabel.Caption := PageDescription;
  UninstallProgressForm.InnerNotebook.ActivePage := UninstallProgressForm.InstallingPage;
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
begin
  if CurUninstallStep = usUninstall then
    KillPythonRuntimeProcesses();
  if CurUninstallStep <> usPostUninstall then
    Exit;
  DelTree(ExpandConstant('{localappdata}\{#AppId}'), True, True, True);
  if DeleteLocalData then
    DelTree(ExpandConstant('{userappdata}\{#AppId}'), True, True, True);
end;
