unit uStartupDrives;

{$mode objfpc}{$H+}

interface

uses
  Classes, uDrive;

type
  // A single publication from the worker to the main thread. No form,
  // window handle or drive button is shared with the worker.
  IStartupDriveScan = interface
    function TakeResult(out Drives: TDrivesList; out Elapsed: QWord): Boolean;
    procedure Cancel;
  end;

function StartDriveScan(UpperCase, ShowColon: Boolean; Compare: TListSortCompare): IStartupDriveScan;

implementation

uses
  SysUtils, ActiveX, uDriveWatcher, uShellFileSource
  {$IFDEF DC_STARTUP_TEST}, uDebug{$ENDIF};

type
  TDriveScan = class(TInterfacedObject, IStartupDriveScan)
  private
    FUpperCase, FShowColon: Boolean;
    FCompare: TListSortCompare;
    FReady, FCancelled: LongInt;
    FDrives: TDrivesList;
    FElapsed: QWord;
    procedure Run;
    function Cancelled: Boolean;
  public
    destructor Destroy; override;
    function TakeResult(out Drives: TDrivesList; out Elapsed: QWord): Boolean;
    procedure Cancel;
  end;

function StartDriveScan(UpperCase, ShowColon: Boolean; Compare: TListSortCompare): IStartupDriveScan;
var
  Scan: TDriveScan;
begin
  Scan := TDriveScan.Create;
  Result := Scan;
  Scan.FUpperCase := UpperCase;
  Scan.FShowColon := ShowColon;
  Scan.FCompare := Compare;
  // ExecuteInThread takes a method pointer, not an interface reference.
  // Hold one extra reference until Run returns, even if the form closes.
  Scan._AddRef;
  try
    TThread.ExecuteInThread(@Scan.Run);
  except
    Scan._Release;
    raise;
  end;
end;

procedure TDriveScan.Run;
var
  Started: QWord;
begin
  Started := GetTickCount64;
  try
    try
      {$IFDEF DC_STARTUP_TEST}
      if GetEnvironmentVariable('DC_TEST_DRIVE_DELAY_MS') = '5000' then
      begin
        DCDebug('FastStart: drive delay 5000');
        Sleep(5000);
      end;
      {$ENDIF}
      if Cancelled then Exit;
      FDrives := TDriveWatcher.GetDetailedDrivesList(FUpperCase, FShowColon);
      if Cancelled then Exit;
      FDrives.Sort(FCompare);
      // Keep the original ordering: letters first, portable devices last.
      // All shell objects are created and released inside this COM apartment.
      if (Win32MajorVersion > 5) and (CoInitializeEx(nil, COINIT_APARTMENTTHREADED) >= 0) then
      try
        TShellFileSource.ListDrives(FDrives, FUpperCase);
      finally
        CoUninitialize;
      end;
    except
      // A failing shell provider must not discard the local drive list.
      // If no list was obtained, the form retains its initial letters.
      on E: Exception do ;
    end;
  finally
    FElapsed := GetTickCount64 - Started;
    InterlockedExchange(FReady, 1);
    _Release;
  end;
end;

function TDriveScan.TakeResult(out Drives: TDrivesList; out Elapsed: QWord): Boolean;
begin
  Result := InterlockedCompareExchange(FReady, 0, 1) = 1;
  if not Result then Exit;
  Drives := FDrives;
  FDrives := nil;
  Elapsed := FElapsed;
end;

function TDriveScan.Cancelled: Boolean;
begin
  Result := InterlockedCompareExchange(FCancelled, 0, 0) <> 0;
end;

procedure TDriveScan.Cancel;
begin
  InterlockedExchange(FCancelled, 1);
end;

destructor TDriveScan.Destroy;
begin
  FDrives.Free;
  inherited Destroy;
end;

end.
