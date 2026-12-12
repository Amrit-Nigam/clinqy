#if (PREPROCVER >> 8) != (EncodeVer(6, 7, 4, 0) >> 8)
  #error Install Inno Setup 6.7.4 to build the Clinqy installer.
#endif

#ifndef ClinqyVersion
  #error ClinqyVersion must come from windows/Cargo.toml
#endif

[Setup]
AppId=Clinqy.Windows
AppName=Clinqy
AppVersion={#ClinqyVersion}
DefaultDirName={localappdata}\Programs\Clinqy
DisableDirPage=yes
DisableProgramGroupPage=yes
DisableWelcomePage=no
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0.18362
Uninstallable=no
CloseApplications=no
RestartApplications=no
ChangesEnvironment=yes
SetupIconFile=..\assets\clinqy.ico
WizardStyle=modern
OutputBaseFilename=Clinqy-windows-x64

[Files]
Source: "..\dist\Clinqy-windows-x64.zip"; DestName: "payload.zip"; Flags: dontcopy
Source: "..\scripts\install.ps1"; Flags: dontcopy

[Code]
var
  Progress: TOutputMarqueeProgressWizardPage;
  StopButton: TNewButton;
  CancelFile, LastError: String;
  Installed, MissingWebView: Boolean;

procedure RequestCancel(Sender: TObject);
begin
  if SaveStringToFile(CancelFile, 'cancel', False) then begin
    StopButton.Enabled := False;
    Progress.SetText('Cancelling installation...', 'Clinqy will restore any files it replaced.');
  end;
end;

procedure InitializeWizard;
begin
  Progress := CreateOutputMarqueeProgressPage('Installing Clinqy', 'Installing for your Windows account');
  StopButton := TNewButton.Create(Progress.Surface);
  StopButton.Parent := Progress.Surface;
  StopButton.Top := ScaleY(101);
  StopButton.Width := ScaleX(128);
  StopButton.Height := ScaleY(26);
  StopButton.Caption := 'Cancel installation';
  StopButton.OnClick := @RequestCancel;
  CancelFile := ExpandConstant('{tmp}\cancel-install');
end;

procedure WorkerOutput(const Line: String; const Error, FirstLine: Boolean);
begin
  if Error or (Pos('ERROR: ', Line) = 1) then
    LastError := LastError + Line + #13#10
  else if StopButton.Enabled then begin
    Progress.SetText(Line, '');
    Progress.Animate;
  end;
end;

function NextButtonClick(CurPageID: Integer): Boolean;
var
  Args: String;
  Code: Integer;
  Interrupted: Boolean;
begin
  Result := True;
  if (CurPageID <> wpReady) or Installed then
    exit;

  Result := False;
  DeleteFile(CancelFile);
  ExtractTemporaryFile('payload.zip');
  ExtractTemporaryFile('install.ps1');
  Interrupted := False;
  repeat
    Args := '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File ' +
      AddQuotes(ExpandConstant('{tmp}\install.ps1')) + ' -Zip ' +
      AddQuotes(ExpandConstant('{tmp}\payload.zip')) + ' -Installer -NoStart -CancelFile ' +
      AddQuotes(CancelFile);
    if Interrupted then
      Args := Args + ' -Interrupt';
    LastError := '';
    StopButton.Enabled := True;
    Progress.SetText('Preparing application files...', '');
    Progress.Show;
    try
      Progress.Animate;
      if not ExecAndLogOutput(ExpandConstant('{sys}\WindowsPowerShell\v1.0\powershell.exe'),
          Args, ExpandConstant('{tmp}'), SW_HIDE, ewWaitUntilTerminated, Code, @WorkerOutput) then begin
        LastError := 'Windows could not start the installation worker. ' + SysErrorMessage(Code);
        Code := 1;
      end;
    finally
      Progress.Hide;
    end;
    if Code <> 10 then
      break;
    if WizardSilent or Interrupted then
      break;
    Interrupted := MsgBox('Clinqy is working on a task. Stop that task and install now? ' +
      'Choose No to let it finish, then click Install again.', mbConfirmation, MB_YESNO or MB_DEFBUTTON2) = IDYES;
  until not Interrupted;

  Installed := (Code = 0) or (Code = 12);
  MissingWebView := Code = 12;
  Result := Installed;
  if not Installed and (Code <> 11) and ((Code <> 10) or WizardSilent or Interrupted) then begin
    if LastError = '' then
      LastError := 'The installation worker returned exit code ' + IntToStr(Code) + '.';
    SuppressibleMsgBox(LastError, mbError, MB_OK, IDOK);
  end;
end;

procedure CancelButtonClick(CurPageID: Integer; var Cancel, Confirm: Boolean);
begin
  if CurPageID = Progress.ID then begin
    RequestCancel(nil);
    Cancel := False;
    Confirm := False;
  end;
end;

procedure CurStepChanged(CurStep: TSetupStep);
var
  Code: Integer;
  AppExe: String;
begin
  if (CurStep <> ssDone) or (not Installed) then
    exit;
  if MissingWebView then begin
    if not WizardSilent then
      if MsgBox('Clinqy is installed. Setup needs the Microsoft WebView2 Runtime. Open the Microsoft download page?',
          mbInformation, MB_YESNO) = IDYES then
        ShellExec('open', 'https://go.microsoft.com/fwlink/p/?LinkId=2124703', '', '', SW_SHOWNORMAL, ewNoWait, Code);
    exit;
  end;
  AppExe := ExpandConstant('{localappdata}\Programs\Clinqy\ClinqyApp.exe');
  if not Exec(AppExe, '--login --installer-launch', ExtractFileDir(AppExe), SW_SHOWNORMAL, ewNoWait, Code) then begin
    SuppressibleMsgBox('Clinqy is installed, but Windows could not start it. Open Clinqy from the Start menu.',
      mbError, MB_OK, IDOK);
    exit;
  end;
  if not WizardSilent then
    if not Exec(AppExe, '--installer-setup', ExtractFileDir(AppExe), SW_SHOWNORMAL, ewNoWait, Code) then
      MsgBox('Clinqy is installed, but guided setup could not open. Try clinqy setup in a new terminal.',
        mbError, MB_OK);
end;
