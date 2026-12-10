# Universal Disk Writer — Windows desktop app
# Created by Dylan. Requires Windows PowerShell 5.1 and administrator rights.

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName PresentationFramework,PresentationCore,WindowsBase
[System.Windows.Forms.Application]::EnableVisualStyles()

# Show startup errors instead of letting the launcher close over them.
trap {
    $details = "{0}`r`n`r`nAt line {1}." -f $_.Exception.Message, $_.InvocationInfo.ScriptLineNumber
    try { [System.Windows.Forms.MessageBox]::Show($details, 'Universal Disk Writer — startup error', 'OK', 'Error') | Out-Null }
    catch { [Console]::Error.WriteLine($details) }
    break
}

if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    $argsLine = '-NoProfile -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}"' -f $PSCommandPath
    Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList $argsLine
    exit
}

$nativeCode = @'
using System;
using System.IO;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Windows.Forms;
using System.Runtime.InteropServices;
using System.ComponentModel;
using System.Security.Cryptography;
using System.Text;

public class UdwImageInfo {
    public long Size;
    public string Sha256;
    public bool IsIso9660;
    public bool HasElTorito;
    public bool HasHybridMbr;
}

public static class UdwNative {
    const uint GENERIC_READ = 0x80000000;
    const uint GENERIC_WRITE = 0x40000000;
    const uint SHARE_READ = 1;
    const uint SHARE_WRITE = 2;
    const uint OPEN_EXISTING = 3;
    const uint FSCTL_LOCK_VOLUME = 0x00090018;
    const uint FSCTL_DISMOUNT_VOLUME = 0x00090020;
    static readonly IntPtr INVALID_HANDLE_VALUE = new IntPtr(-1);

    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    static extern IntPtr CreateFile(string name, uint access, uint share, IntPtr security, uint creation, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern bool DeviceIoControl(IntPtr handle, uint code, IntPtr inBuffer, uint inSize, IntPtr outBuffer, uint outSize, out uint returned, IntPtr overlapped);
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern bool FlushFileBuffers(IntPtr handle);
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern bool ReadFile(IntPtr handle, byte[] buffer, uint count, out uint read, IntPtr overlapped);
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern bool CloseHandle(IntPtr handle);

    public static IntPtr LockAndDismount(string letter) {
        string path = @"\\.\" + letter + ":";
        IntPtr h = CreateFile(path, GENERIC_READ | GENERIC_WRITE, SHARE_READ | SHARE_WRITE, IntPtr.Zero, OPEN_EXISTING, 0, IntPtr.Zero);
        if (h == INVALID_HANDLE_VALUE) throw new Win32Exception(Marshal.GetLastWin32Error(), "Could not open volume " + letter + ":");
        uint returned;
        if (!DeviceIoControl(h, FSCTL_LOCK_VOLUME, IntPtr.Zero, 0, IntPtr.Zero, 0, out returned, IntPtr.Zero)) {
            int e = Marshal.GetLastWin32Error(); CloseHandle(h);
            throw new Win32Exception(e, "Could not lock volume " + letter + ":. Close any files or apps using it and try again.");
        }
        if (!DeviceIoControl(h, FSCTL_DISMOUNT_VOLUME, IntPtr.Zero, 0, IntPtr.Zero, 0, out returned, IntPtr.Zero)) {
            int e = Marshal.GetLastWin32Error(); CloseHandle(h);
            throw new Win32Exception(e, "Could not dismount volume " + letter + ":");
        }
        return h;
    }
    public static void Close(IntPtr h) { if (h != IntPtr.Zero && h != INVALID_HANDLE_VALUE) CloseHandle(h); }

    public static void WriteImage(int diskNumber, string imagePath, Action<long,long> report, Func<bool> cancelled) {
        IntPtr raw = IntPtr.Zero;
        var locks = new System.Collections.Generic.List<IntPtr>();
        try {
            using (var image = new FileStream(imagePath, FileMode.Open, FileAccess.Read, FileShare.Read)) {
                long total = image.Length;
                if (total <= 0) throw new InvalidDataException("The selected image file is empty.");
                string rawPath = @"\\.\PhysicalDrive" + diskNumber;
                raw = CreateFile(rawPath, GENERIC_READ | GENERIC_WRITE, SHARE_READ | SHARE_WRITE, IntPtr.Zero, OPEN_EXISTING, 0, IntPtr.Zero);
                if (raw == INVALID_HANDLE_VALUE) { raw = IntPtr.Zero; throw new Win32Exception(Marshal.GetLastWin32Error(), "Could not open the selected disk for writing."); }

                // Lock and dismount every mounted volume on this physical disk before writing.
                foreach (var part in GetPartitions(diskNumber)) {
                    if (!String.IsNullOrWhiteSpace(part)) locks.Add(LockAndDismount(part));
                }

                byte[] buffer = new byte[1024 * 1024];
                long done = 0;
                using (var disk = new FileStream(new Microsoft.Win32.SafeHandles.SafeFileHandle(raw, false), FileAccess.Write, buffer.Length, false)) {
                    int read;
                    while ((read = image.Read(buffer, 0, buffer.Length)) > 0) {
                        if (cancelled()) throw new OperationCanceledException("Writing was cancelled. The selected disk may now contain a partial image.");
                        disk.Write(buffer, 0, read);
                        done += read;
                        report(done, total);
                    }
                    disk.Flush(true);
                }
                if (!FlushFileBuffers(raw)) throw new Win32Exception(Marshal.GetLastWin32Error(), "Could not flush the final data to disk.");
            }
        } finally {
            foreach (var h in locks) Close(h);
            if (raw != IntPtr.Zero) Close(raw);
        }
    }

    public static void VerifyImage(int diskNumber, string imagePath, Action<long,long> report, Func<bool> cancelled) {
        IntPtr raw = IntPtr.Zero;
        try {
            using (var image = new FileStream(imagePath, FileMode.Open, FileAccess.Read, FileShare.Read)) {
                long total = image.Length;
                string rawPath = @"\\.\PhysicalDrive" + diskNumber;
                raw = CreateFile(rawPath, GENERIC_READ, SHARE_READ | SHARE_WRITE, IntPtr.Zero, OPEN_EXISTING, 0, IntPtr.Zero);
                if (raw == INVALID_HANDLE_VALUE) { raw = IntPtr.Zero; throw new Win32Exception(Marshal.GetLastWin32Error(), "Could not reopen the target disk for verification."); }
                byte[] expected = new byte[1024 * 1024];
                byte[] actual = new byte[1024 * 1024];
                long done = 0;
                using (var disk = new FileStream(new Microsoft.Win32.SafeHandles.SafeFileHandle(raw, false), FileAccess.Read, expected.Length, false)) {
                    int count;
                    while ((count = image.Read(expected, 0, expected.Length)) > 0) {
                        if (cancelled()) throw new OperationCanceledException("Verification was cancelled.");
                        int received = 0;
                        while (received < count) {
                            int n = disk.Read(actual, received, count - received);
                            if (n <= 0) throw new EndOfStreamException("The target disk ended before the image data was fully read back.");
                            received += n;
                        }
                        for (int i = 0; i < count; i++) {
                            if (expected[i] != actual[i]) throw new InvalidDataException("Read-back verification failed at byte offset " + (done + i).ToString() + ". The written data does not match the ISO.");
                        }
                        done += count;
                        report(done, total);
                    }
                }
            }
        } finally { if (raw != IntPtr.Zero) Close(raw); }
    }

    public static UdwImageInfo InspectImage(string imagePath, Action<long,long> report) {
        var info = new UdwImageInfo();
        byte[] sector = new byte[2048];
        using (var image = new FileStream(imagePath, FileMode.Open, FileAccess.Read, FileShare.Read)) {
            info.Size = image.Length;
            for (int index = 16; index < 80 && ((long)(index + 1) * 2048) <= image.Length; index++) {
                image.Position = (long)index * 2048;
                int read = 0;
                while (read < sector.Length) { int n = image.Read(sector, read, sector.Length - read); if (n == 0) break; read += n; }
                if (read != sector.Length) break;
                if (Encoding.ASCII.GetString(sector, 1, 5) != "CD001" || sector[6] != 1) break;
                if (sector[0] == 1) info.IsIso9660 = true;
                if (sector[0] == 0 && Encoding.ASCII.GetString(sector, 7, 23).StartsWith("EL TORITO SPECIFICATION", StringComparison.Ordinal)) info.HasElTorito = true;
                if (sector[0] == 255) break;
            }
            if (image.Length >= 512) {
                image.Position = 446;
                byte[] mbr = new byte[66];
                int got = image.Read(mbr, 0, mbr.Length);
                if (got == mbr.Length && mbr[64] == 0x55 && mbr[65] == 0xAA) {
                    for (int entry = 0; entry < 4; entry++) if (mbr[entry * 16 + 4] != 0) info.HasHybridMbr = true;
                }
            }
            image.Position = 0;
            using (var sha = SHA256.Create()) {
                byte[] buffer = new byte[1024 * 1024];
                long done = 0;
                int count;
                while ((count = image.Read(buffer, 0, buffer.Length)) > 0) {
                    sha.TransformBlock(buffer, 0, count, buffer, 0);
                    done += count;
                    report(done, image.Length);
                }
                sha.TransformFinalBlock(new byte[0], 0, 0);
                info.Sha256 = BitConverter.ToString(sha.Hash).Replace("-", "");
            }
        }
        return info;
    }
    static System.Collections.Generic.List<string> GetPartitions(int number) {
        var result = new System.Collections.Generic.List<string>();
        // Drive letters are supplied by the PowerShell caller through a process-wide list.
        string letters = Environment.GetEnvironmentVariable("UDW_VOLUME_LETTERS_" + number) ?? "";
        foreach (string letter in letters.Split(new char[]{';'}, StringSplitOptions.RemoveEmptyEntries)) result.Add(letter);
        return result;
    }
}

public class UdwGlassPanel : Panel {
    public int Radius { get; set; }
    public UdwGlassPanel() { Radius = 22; SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true); }
    GraphicsPath Shape(Rectangle r, int radius) {
        int d = radius * 2; var p = new GraphicsPath();
        p.AddArc(r.Left, r.Top, d, d, 180, 90); p.AddArc(r.Right-d, r.Top, d, d, 270, 90);
        p.AddArc(r.Right-d, r.Bottom-d, d, d, 0, 90); p.AddArc(r.Left, r.Bottom-d, d, d, 90, 90); p.CloseFigure(); return p;
    }
    protected override void OnPaintBackground(PaintEventArgs e) {
        e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
        var r = new Rectangle(1,1,Math.Max(1,Width-3),Math.Max(1,Height-3));
        using (var path = Shape(r, Radius)) using (var brush = new LinearGradientBrush(r, Color.FromArgb(63,39,83), Color.FromArgb(39,24,59), 90f)) e.Graphics.FillPath(brush,path);
        using (var path = Shape(r, Radius)) using (var pen = new Pen(Color.FromArgb(177,112,221), 1.3f)) e.Graphics.DrawPath(pen,path);
    }
}

public class UdwWriteButton : Button {
    bool hot = false, down = false;
    public UdwWriteButton() { SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true); FlatStyle = FlatStyle.Flat; FlatAppearance.BorderSize = 0; UseVisualStyleBackColor = false; }
    GraphicsPath Shape(Rectangle r) { int d = r.Height; var p = new GraphicsPath(); p.AddArc(r.Left,r.Top,d,d,90,180); p.AddArc(r.Right-d,r.Top,d,d,270,180); p.CloseFigure(); return p; }
    protected override void OnMouseEnter(EventArgs e) { hot=true; Invalidate(); base.OnMouseEnter(e); }
    protected override void OnMouseLeave(EventArgs e) { hot=false; down=false; Invalidate(); base.OnMouseLeave(e); }
    protected override void OnMouseDown(MouseEventArgs e) { down=true; Invalidate(); base.OnMouseDown(e); }
    protected override void OnMouseUp(MouseEventArgs e) { down=false; Invalidate(); base.OnMouseUp(e); }
    protected override void OnPaint(PaintEventArgs e) {
        e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
        var r = new Rectangle(2,2,Math.Max(1,Width-5),Math.Max(1,Height-5));
        var top = Enabled ? (down ? Color.FromArgb(111,20,202) : hot ? Color.FromArgb(202,76,255) : Color.FromArgb(176,43,248)) : Color.FromArgb(91,65,111);
        var bottom = Enabled ? Color.FromArgb(91,0,177) : Color.FromArgb(62,47,74);
        using (var path = Shape(r)) using (var brush = new LinearGradientBrush(r,top,bottom,90f)) e.Graphics.FillPath(brush,path);
        using (var path = Shape(r)) using (var pen = new Pen(Color.FromArgb(210,185,255),1.2f)) e.Graphics.DrawPath(pen,path);
        TextRenderer.DrawText(e.Graphics,Text,Font,r,Enabled ? Color.White : Color.FromArgb(170,160,180),TextFormatFlags.HorizontalCenter|TextFormatFlags.VerticalCenter|TextFormatFlags.SingleLine);
    }
}

public class UdwLogo : Panel {
    public UdwLogo() { SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true); }
    GraphicsPath Shape(Rectangle r, int radius) { int d=radius*2; var p=new GraphicsPath(); p.AddArc(r.Left,r.Top,d,d,180,90); p.AddArc(r.Right-d,r.Top,d,d,270,90); p.AddArc(r.Right-d,r.Bottom-d,d,d,0,90); p.AddArc(r.Left,r.Bottom-d,d,d,90,90); p.CloseFigure(); return p; }
    protected override void OnPaintBackground(PaintEventArgs e) {
        e.Graphics.SmoothingMode=SmoothingMode.AntiAlias; var r=new Rectangle(2,2,Width-5,Height-5);
        using(var p=Shape(r,25)) using(var b=new LinearGradientBrush(r,Color.FromArgb(194,72,255),Color.FromArgb(91,0,187),55f)) e.Graphics.FillPath(b,p);
        using(var p=Shape(r,25)) using(var pen=new Pen(Color.FromArgb(226,180,255),1.5f)) e.Graphics.DrawPath(pen,p);
        float cx=Width/2f, cy=Height*.39f, radius=Width*.25f;
        using(var b=new SolidBrush(Color.FromArgb(245,224,255))) e.Graphics.FillEllipse(b,cx-radius,cy-radius,radius*2,radius*2);
        using(var pen=new Pen(Color.FromArgb(118,24,190),Math.Max(2,Width*.045f))) { e.Graphics.DrawEllipse(pen,cx-radius*.29f,cy-radius*.29f,radius*.58f,radius*.58f); e.Graphics.DrawEllipse(pen,cx-radius*.09f,cy-radius*.09f,radius*.18f,radius*.18f); }
        using(var pen=new Pen(Color.FromArgb(245,224,255),Math.Max(4,Width*.07f))) { pen.StartCap=LineCap.Round; pen.EndCap=LineCap.Round; e.Graphics.DrawLine(pen,cx,cy+radius*.9f,cx,Height*.73f); e.Graphics.DrawLine(pen,cx,Height*.73f,cx-Width*.13f,Height*.62f); e.Graphics.DrawLine(pen,cx,Height*.73f,cx+Width*.13f,Height*.62f); }
        var bar=Rectangle.Round(new RectangleF(Width*.18f,Height*.76f,Width*.64f,Height*.12f));
        using(var p=Shape(bar,Math.Min(bar.Height/2,Math.Max(3,(int)(Width*.04f))))) using(var b=new SolidBrush(Color.FromArgb(243,221,255))) e.Graphics.FillPath(b,p);
    }
}

public class UdwAccent : Panel {
    public UdwAccent() { SetStyle(ControlStyles.UserPaint|ControlStyles.AllPaintingInWmPaint|ControlStyles.OptimizedDoubleBuffer|ControlStyles.ResizeRedraw,true); BackColor=Color.Transparent; }
    protected override void OnPaint(PaintEventArgs e) { e.Graphics.SmoothingMode=SmoothingMode.AntiAlias; using(var p=new Pen(Color.FromArgb(192,55,247),5f)){p.StartCap=LineCap.Round;p.EndCap=LineCap.Round; e.Graphics.DrawBezier(p,2,Height-3,Width*.28f,1,Width*.65f,1,Width-3,Height-5);} }
}
'@
Add-Type -TypeDefinition $nativeCode -ReferencedAssemblies 'System.dll','System.Core.dll','System.Drawing.dll','System.Windows.Forms.dll'

$script:disks = @()
$script:isoPath = ''
$script:logDirectory = Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)) 'UniversalDiskWriter\Logs'
$script:currentLogPath = $null
$script:bg = $null
$script:colors = @{
    window = [System.Drawing.Color]::FromArgb(22, 11, 34)
    panel = [System.Drawing.Color]::FromArgb(39, 23, 58)
    panel2 = [System.Drawing.Color]::FromArgb(51, 31, 75)
    purple = [System.Drawing.Color]::FromArgb(151, 71, 255)
    light = [System.Drawing.Color]::FromArgb(242, 229, 255)
    muted = [System.Drawing.Color]::FromArgb(190, 164, 218)
    border = [System.Drawing.Color]::FromArgb(111, 72, 147)
    warning = [System.Drawing.Color]::FromArgb(255, 189, 231)
}

function Format-Size([long]$bytes) {
    if ($bytes -ge 1TB) { return ('{0:N2} TB' -f ($bytes / 1TB)) }
    if ($bytes -ge 1GB) { return ('{0:N1} GB' -f ($bytes / 1GB)) }
    return ('{0:N0} MB' -f ($bytes / 1MB))
}

function Write-OperationLog([string]$level,[string]$message) {
    if (-not $script:currentLogPath) { return }
    try {
        $safeMessage = $message -replace '[\r\n]+',' '
        $line = ('[{0}] [{1}] {2}{3}' -f [DateTimeOffset]::Now.ToString('o'),$level,$safeMessage,[Environment]::NewLine)
        [System.IO.File]::AppendAllText($script:currentLogPath,$line,[System.Text.UTF8Encoding]::new($false))
    } catch { }
}

function New-InspectionLog([string]$imagePath) {
    [void](New-Item -ItemType Directory -Path $script:logDirectory -Force)
    $stamp = [DateTime]::Now.ToString('yyyyMMdd-HHmmss-fff')
    $suffix = [Guid]::NewGuid().ToString('N').Substring(0,8)
    $script:currentLogPath = Join-Path $script:logDirectory ("UniversalDiskWriter-ISOCheck-{0}-{1}.log" -f $stamp,$suffix)
    $started = [DateTimeOffset]::Now.ToString('o')
    $header = "Universal Disk Writer ISO inspection log — Beta 1.3`r`nStarted: $started`r`nImage: $imagePath`r`n`r`n"
    [System.IO.File]::WriteAllText($script:currentLogPath,$header,[System.Text.UTF8Encoding]::new($false))
    Write-OperationLog 'INFO' 'ISO structure scan and SHA-256 calculation started.'
    return $script:currentLogPath
}

function New-OperationLog($disk,[string]$imagePath,$imageInfo) {
    [void](New-Item -ItemType Directory -Path $script:logDirectory -Force)
    $stamp = [DateTime]::Now.ToString('yyyyMMdd-HHmmss-fff')
    $suffix = [Guid]::NewGuid().ToString('N').Substring(0,8)
    $script:currentLogPath = Join-Path $script:logDirectory ("UniversalDiskWriter-{0}-{1}.log" -f $stamp,$suffix)
    $letters = if ($disk.Letters.Count) { (($disk.Letters | ForEach-Object { "${_}:" }) -join ', ') } else { 'None' }
    $model = if ([string]::IsNullOrWhiteSpace($disk.Name)) { 'Unknown model' } else { $disk.Name.Trim() }
    $markers = @()
    if ($imageInfo.IsIso9660) { $markers += 'ISO 9660' }
    if ($imageInfo.HasElTorito) { $markers += 'El Torito' }
    if ($imageInfo.HasHybridMbr) { $markers += 'Hybrid MBR' }
    if (-not $markers.Count) { $markers += 'None recognized' }
    $header = @(
        'Universal Disk Writer operation log — Beta 1.3'
        ('Started: {0}' -f [DateTimeOffset]::Now.ToString('o'))
        ('Image: {0}' -f $imagePath)
        ('Image size: {0} ({1} bytes)' -f (Format-Size $imageInfo.Size),$imageInfo.Size)
        ('SHA-256: {0}' -f $imageInfo.Sha256)
        ('Image markers: {0}' -f ($markers -join ', '))
        ('Target disk: Disk {0}' -f $disk.Number)
        ('Model: {0}' -f $model)
        ('Capacity: {0} ({1} bytes)' -f (Format-Size $disk.Size),$disk.Size)
        ('Connection: {0}' -f $disk.Bus)
        ('Drive letters: {0}' -f $letters)
        ''
    ) -join [Environment]::NewLine
    [System.IO.File]::WriteAllText($script:currentLogPath,$header,[System.Text.UTF8Encoding]::new($false))
    Write-OperationLog 'INFO' 'Preflight passed; user confirmed whole-disk erase.'
    return $script:currentLogPath
}

function Get-DriveList {
    $result = @()
    foreach ($disk in (Get-Disk | Where-Object { $_.OperationalStatus -contains 'Online' -and $_.Size -gt 0 } | Sort-Object Number)) {
        $letters = @()
        try { $letters = @(Get-Partition -DiskNumber $disk.Number -ErrorAction Stop | Where-Object DriveLetter | ForEach-Object { [string]$_.DriveLetter }) } catch { }
        $result += [pscustomobject]@{
            Number = [int]$disk.Number
            Name = [string]$disk.FriendlyName
            Bus = [string]$disk.BusType
            Size = [long]$disk.Size
            IsUsb = ([string]$disk.BusType -eq 'USB')
            IsSystem = ([bool]$disk.IsSystem -or [bool]$disk.IsBoot)
            Letters = $letters
            Serial = [string]$disk.SerialNumber
        }
    }
    return $result
}

$wpfXaml = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'UniversalDiskWriter.xaml'))
$reader = New-Object System.Xml.XmlNodeReader ([xml]$wpfXaml)
$window = [System.Windows.Markup.XamlReader]::Load($reader)
$driveCombo = $window.FindName('DriveCombo')
$driveDetails = $window.FindName('DriveDetails')
$internalCheck = $window.FindName('InternalCheck')
$isoBox = $window.FindName('IsoBox')
$isoDetails = $window.FindName('IsoDetails')
$browseButton = $window.FindName('BrowseButton')
$writeButton = $window.FindName('WriteButton')
$status = $window.FindName('StatusText')
$openLogsButton = $window.FindName('OpenLogsButton')
$progress = $window.FindName('Progress')
$themeSelector = $window.FindName('ThemeSelector')
$script:themeConfigPath = Join-Path $PSScriptRoot 'config.json'
$script:imageInfo = $null
$script:inspectionPending = $false
$writeButton.IsEnabled = $false
$script:themePalettes = @{
    Violet = @{
        ThemeWindowTopColor='#F01B0A2C'; ThemeWindowMidColor='#F532174B'; ThemeWindowBottomColor='#F0180927';
        ThemeCardTopColor='#C65A3A73'; ThemeCardBottomColor='#B936204F'; ThemeControlTopColor='#D06B4A85'; ThemeControlBottomColor='#C64E326F';
        ThemeAccentTopColor='#FFD448F4'; ThemeAccentMidColor='#FFB522E9'; ThemeAccentBottomColor='#FF8509C7';
        ThemeLogoTopColor='#FFD74FFF'; ThemeLogoMidColor='#FF9420E0'; ThemeLogoBottomColor='#FF610FB4'; ThemeShadowColor='#858514CE'; ThemeButtonShadowColor='#FFA323FF';
        ThemeTextBrush='#FFF7EBFF'; ThemeMutedBrush='#FFC5A4DF'; ThemeAccentBrush='#FFD19CFF'; ThemeBorderBrush='#FFD39BFA'; ThemeCardBorderBrush='#FFC17BEA'; ThemeControlBorderBrush='#FFC58CEE'; ThemeLogoBorderBrush='#FFE8C0FF'; ThemeBrowseBorderBrush='#FFD9B3FF'; ThemeWriteBorderBrush='#FFE6C9FF';
        ThemeBrowseBrush='#B57C53A8'; ThemeBrowseHoverBrush='#C2966CC0'; ThemeComboItemBrush='#FF39234F'; ThemeComboHoverBrush='#FF70458E'; ThemeComboSelectedBrush='#FF593572'; ThemeComboArrowBrush='#FFE7C9FF';
        ThemeCheckBrush='#FF362049'; ThemeCheckBorderBrush='#FFD09AF7'; ThemeCheckSelectedBrush='#FF9636E2'; ThemeChromeHoverBrush='#FF704C8A'; ThemeIconLightBrush='#FFF7EAFF'; ThemeIconDarkBrush='#FF7819BB'; ThemeProgressBrush='#FFCF4BFA'; ThemeProgressTrackBrush='#FF30183E'
    }
    Ocean = @{
        ThemeWindowTopColor='#F00A172A'; ThemeWindowMidColor='#F0173150'; ThemeWindowBottomColor='#F0061426';
        ThemeCardTopColor='#C63B5B7B'; ThemeCardBottomColor='#B9263E5B'; ThemeControlTopColor='#D04D7294'; ThemeControlBottomColor='#C6385879';
        ThemeAccentTopColor='#FF53D9FF'; ThemeAccentMidColor='#FF1B9FEA'; ThemeAccentBottomColor='#FF075CAF';
        ThemeLogoTopColor='#FF56D9FF'; ThemeLogoMidColor='#FF1B8FD0'; ThemeLogoBottomColor='#FF0A4B91'; ThemeShadowColor='#8045BCE8'; ThemeButtonShadowColor='#FF32BDF5';
        ThemeTextBrush='#FFF0FAFF'; ThemeMutedBrush='#FFAACCE5'; ThemeAccentBrush='#FF7ED6FF'; ThemeBorderBrush='#FF79CFFF'; ThemeCardBorderBrush='#FF6EBCEB'; ThemeControlBorderBrush='#FF82D1F4'; ThemeLogoBorderBrush='#FFB9EAFF'; ThemeBrowseBorderBrush='#FF9EDFFF'; ThemeWriteBorderBrush='#FFB6E8FF';
        ThemeBrowseBrush='#B54A82A5'; ThemeBrowseHoverBrush='#C26AB5D9'; ThemeComboItemBrush='#FF1D3852'; ThemeComboHoverBrush='#FF315E7E'; ThemeComboSelectedBrush='#FF285271'; ThemeComboArrowBrush='#FFD4F2FF';
        ThemeCheckBrush='#FF162D44'; ThemeCheckBorderBrush='#FF83C8EA'; ThemeCheckSelectedBrush='#FF1384C2'; ThemeChromeHoverBrush='#FF285575'; ThemeIconLightBrush='#FFE8F8FF'; ThemeIconDarkBrush='#FF075D9A'; ThemeProgressBrush='#FF45C9F2'; ThemeProgressTrackBrush='#FF1D3448'
    }
    Emerald = @{
        ThemeWindowTopColor='#F008211F'; ThemeWindowMidColor='#F0123B35'; ThemeWindowBottomColor='#F0051918';
        ThemeCardTopColor='#C63B695B'; ThemeCardBottomColor='#B927493F'; ThemeControlTopColor='#D04A7969'; ThemeControlBottomColor='#C6376255';
        ThemeAccentTopColor='#FF53E6B1'; ThemeAccentMidColor='#FF16C98D'; ThemeAccentBottomColor='#FF07895C';
        ThemeLogoTopColor='#FF55E7B2'; ThemeLogoMidColor='#FF13B982'; ThemeLogoBottomColor='#FF056B4C'; ThemeShadowColor='#8050D9A6'; ThemeButtonShadowColor='#FF2DD598';
        ThemeTextBrush='#FFF0FFF8'; ThemeMutedBrush='#FFA7D8C6'; ThemeAccentBrush='#FF72E0B6'; ThemeBorderBrush='#FF78DAB6'; ThemeCardBorderBrush='#FF68C6A3'; ThemeControlBorderBrush='#FF7FD9B8'; ThemeLogoBorderBrush='#FFB6F2D8'; ThemeBrowseBorderBrush='#FF9EE6C8'; ThemeWriteBorderBrush='#FFB5F1D9';
        ThemeBrowseBrush='#B542806B'; ThemeBrowseHoverBrush='#C269B99A'; ThemeComboItemBrush='#FF173A32'; ThemeComboHoverBrush='#FF28634F'; ThemeComboSelectedBrush='#FF215843'; ThemeComboArrowBrush='#FFD8FFEE';
        ThemeCheckBrush='#FF15342D'; ThemeCheckBorderBrush='#FF7BD2AF'; ThemeCheckSelectedBrush='#FF0E9A6D'; ThemeChromeHoverBrush='#FF205242'; ThemeIconLightBrush='#FFE9FFF5'; ThemeIconDarkBrush='#FF08734F'; ThemeProgressBrush='#FF35D49A'; ThemeProgressTrackBrush='#FF19382F'
    }
    Rose = @{
        ThemeWindowTopColor='#F0200C25'; ThemeWindowMidColor='#F03A1741'; ThemeWindowBottomColor='#F0190A21';
        ThemeCardTopColor='#C65F3B69'; ThemeCardBottomColor='#B93B244A'; ThemeControlTopColor='#D0734B79'; ThemeControlBottomColor='#C6513261';
        ThemeAccentTopColor='#FFFF77CF'; ThemeAccentMidColor='#FFEB3BA8'; ThemeAccentBottomColor='#FFAD176F';
        ThemeLogoTopColor='#FFFF77CF'; ThemeLogoMidColor='#FFE4399E'; ThemeLogoBottomColor='#FF981761'; ThemeShadowColor='#80DB48A8'; ThemeButtonShadowColor='#FFFF4FC1';
        ThemeTextBrush='#FFFFF0FA'; ThemeMutedBrush='#FFE2B2D0'; ThemeAccentBrush='#FFFF9BD6'; ThemeBorderBrush='#FFF28BC8'; ThemeCardBorderBrush='#FFE27DBA'; ThemeControlBorderBrush='#FFEB91CC'; ThemeLogoBorderBrush='#FFFFC3E6'; ThemeBrowseBorderBrush='#FFF7B2DD'; ThemeWriteBorderBrush='#FFFFC6E8';
        ThemeBrowseBrush='#B56B477A'; ThemeBrowseHoverBrush='#C58E5F99'; ThemeComboItemBrush='#FF3F1C43'; ThemeComboHoverBrush='#FF70335F'; ThemeComboSelectedBrush='#FF612B55'; ThemeComboArrowBrush='#FFFFDDF0';
        ThemeCheckBrush='#FF351A39'; ThemeCheckBorderBrush='#FFE998CD'; ThemeCheckSelectedBrush='#FFD83291'; ThemeChromeHoverBrush='#FF61345E'; ThemeIconLightBrush='#FFFFEFFA'; ThemeIconDarkBrush='#FF99105F'; ThemeProgressBrush='#FFF65BB9'; ThemeProgressTrackBrush='#FF3C1D3C'
    }
}
$script:preferredTheme = 'Violet'
try {
    if (Test-Path -LiteralPath $script:themeConfigPath) {
        $savedConfig = Get-Content -LiteralPath $script:themeConfigPath -Raw | ConvertFrom-Json
        if ($savedConfig.theme -and $script:themePalettes.ContainsKey([string]$savedConfig.theme)) { $script:preferredTheme = [string]$savedConfig.theme }
    }
} catch { $script:preferredTheme = 'Violet' }
foreach ($themeName in @('Violet','Ocean','Emerald','Rose')) { [void]$themeSelector.Items.Add($themeName) }
$themeSelector.SelectedItem = $script:preferredTheme

function Set-Theme([string]$name) {
    if (-not $script:themePalettes.ContainsKey($name)) { return }
    $palette = $script:themePalettes[$name]
    foreach ($key in $palette.Keys) {
        if ($key.EndsWith('Color')) {
            $window.Resources[$key] = [System.Windows.Media.ColorConverter]::ConvertFromString([string]$palette[$key])
        } else {
            $color = [System.Windows.Media.ColorConverter]::ConvertFromString([string]$palette[$key])
            $window.Resources[$key] = [System.Windows.Media.SolidColorBrush]::new([System.Windows.Media.Color]$color)
        }
    }
    $script:activeTheme = $name
    try {
        $json = [ordered]@{theme=$name} | ConvertTo-Json
        [System.IO.File]::WriteAllText($script:themeConfigPath,$json,[System.Text.UTF8Encoding]::new($false))
    } catch { }
}
Set-Theme $script:preferredTheme
$themeSelector.Add_SelectionChanged({
    $selectedTheme = [string]$themeSelector.SelectedItem
    if ($selectedTheme -and $selectedTheme -ne $script:activeTheme) { Set-Theme $selectedTheme }
})
$window.FindName('CloseButton').Add_Click({$window.Close()})
$window.FindName('MinimizeButton').Add_Click({$window.WindowState=[System.Windows.WindowState]::Minimized})
$window.FindName('MaximizeButton').Add_Click({if($window.WindowState -eq [System.Windows.WindowState]::Maximized){$window.WindowState=[System.Windows.WindowState]::Normal}else{$window.WindowState=[System.Windows.WindowState]::Maximized}})
$window.FindName('TitleBar').Add_MouseLeftButtonDown({if($_.ClickCount -eq 2){if($window.WindowState -eq [System.Windows.WindowState]::Maximized){$window.WindowState=[System.Windows.WindowState]::Normal}else{$window.WindowState=[System.Windows.WindowState]::Maximized}}else{$window.DragMove()}})
$openLogsButton.Add_Click({
    try {
        [void](New-Item -ItemType Directory -Path $script:logDirectory -Force)
        Start-Process -FilePath 'explorer.exe' -ArgumentList ('"{0}"' -f $script:logDirectory)
    } catch {
        [System.Windows.MessageBox]::Show($window,'Could not open the log folder: ' + $_.Exception.Message,'Log folder unavailable',[System.Windows.MessageBoxButton]::OK,[System.Windows.MessageBoxImage]::Error)|Out-Null
    }
})

function Refresh-Drives {
    $selectedNumber = $null
    if ($driveCombo.SelectedItem) { $selectedNumber = $driveCombo.SelectedItem.Tag.Number }
    $driveCombo.Items.Clear()
    try {
        $script:disks = @(Get-DriveList)
        $visible = if ($internalCheck.IsChecked) { $script:disks } else { @($script:disks | Where-Object IsUsb) }
        foreach ($d in $visible) {
            $name = if ([string]::IsNullOrWhiteSpace($d.Name)) { 'Disk' } else { $d.Name.Trim() }
            $letters = if ($d.Letters.Count) { ' (' + (($d.Letters | ForEach-Object { "${_}:" }) -join ', ') + ')' } else { '' }
            $item = New-Object System.Windows.Controls.ComboBoxItem
            $item.Content = ("Disk {0}  •  {1}{2}  •  {3}  •  {4}" -f $d.Number,$name,$letters,(Format-Size $d.Size),$d.Bus)
            $item.Tag = $d
            [void]$driveCombo.Items.Add($item)
            if ($selectedNumber -ne $null -and $d.Number -eq $selectedNumber) { $driveCombo.SelectedItem = $item }
        }
        if ($driveCombo.SelectedIndex -lt 0 -and $driveCombo.Items.Count -gt 0) { $driveCombo.SelectedIndex = 0 }
        Update-DriveDetails
        Update-PreflightStatus
    } catch { $status.Text = 'Could not list drives: ' + $_.Exception.Message }
}

function Update-DriveDetails {
    if (-not $driveCombo.SelectedItem) {
        $driveDetails.Text = 'Select a drive to see its model, capacity, and connection.'
        $driveDetails.ToolTip = $null
        return
    }
    $d = $driveCombo.SelectedItem.Tag
    $letters = if ($d.Letters.Count) { (($d.Letters | ForEach-Object { "${_}:" }) -join ', ') } else { 'No drive letter' }
    $name = if ([string]::IsNullOrWhiteSpace($d.Name)) { 'Unknown model' } else { $d.Name.Trim() }
    $driveDetails.Text = ('Disk {0}  •  {1}  •  {2}  •  {3}  •  {4}' -f $d.Number,$name,(Format-Size $d.Size),$d.Bus,$letters)
    $driveDetails.ToolTip = ('Disk {0}`nModel: {1}`nCapacity: {2}`nConnection: {3}`nDrive letters: {4}`nSerial: {5}' -f $d.Number,$name,(Format-Size $d.Size),$d.Bus,$letters,$d.Serial)
}

function Update-PreflightStatus {
    $writeButton.IsEnabled = (-not $worker.IsBusy) -and (-not $script:inspectionPending) -and ($null -ne $script:imageInfo) -and ($null -ne $driveCombo.SelectedItem)
    if ($script:inspectionPending) { return }
    if (-not $driveCombo.SelectedItem) { $status.Text = 'No eligible drives found. Connect a USB drive or show internal drives.'; return }
    if (-not $script:isoPath) { $status.Text = 'Choose an ISO image to check it before writing.'; return }
    if (-not $script:imageInfo) { $status.Text = 'ISO inspection is required before writing.'; return }
    if ($script:imageInfo.Size -gt $driveCombo.SelectedItem.Tag.Size) { $status.Text = 'Image is larger than the selected drive.'; $writeButton.IsEnabled = $false; return }
    if (-not $script:imageInfo.IsIso9660) { $status.Text = 'Warning: no ISO 9660 signature found. Check this image before writing.'; return }
    if (-not ($script:imageInfo.HasElTorito -or $script:imageInfo.HasHybridMbr)) { $status.Text = 'Warning: no El Torito or hybrid MBR boot marker found.'; return }
    $status.Text = 'Preflight complete. Review the SHA-256 before writing.'
}

$internalCheck.Add_Checked({ Refresh-Drives })
$internalCheck.Add_Unchecked({ Refresh-Drives })
$driveCombo.Add_SelectionChanged({ Update-DriveDetails; Update-PreflightStatus })

$inspectWorker = New-Object System.ComponentModel.BackgroundWorker
$inspectWorker.WorkerReportsProgress = $true
$inspectWorker.add_DoWork({ param($sender,$e)
    $path = [string]$e.Argument
    $e.Result = [UdwNative]::InspectImage($path,[Action[long,long]]{param($done,$total) if($total -gt 0){$sender.ReportProgress([int](($done*100)/$total),[pscustomobject]@{Done=$done;Total=$total})}})
})
$inspectWorker.add_ProgressChanged({ param($sender,$e)
    $progress.Visibility = [System.Windows.Visibility]::Visible
    $progress.Value = [Math]::Min(100,$e.ProgressPercentage)
    $status.Text = 'Checking ISO and calculating SHA-256… {0}%' -f $e.ProgressPercentage
})
$inspectWorker.add_RunWorkerCompleted({ param($sender,$e)
    $script:inspectionPending = $false
    $browseButton.IsEnabled = $true
    $progress.Visibility = [System.Windows.Visibility]::Collapsed
    if ($e.Error) {
        $script:imageInfo = $null
        $isoDetails.Text = 'Could not inspect this image.'
        $baseError = $e.Error.Exception.GetBaseException()
        Write-OperationLog 'ERROR' ('ISO inspection failed ({0}): {1}' -f $baseError.GetType().FullName,$baseError.Message)
        Write-OperationLog 'DETAIL' $e.Error.ToString()
        $status.Text = 'ISO inspection failed: ' + $baseError.Message
        $status.ToolTip = ($status.Text + "`r`n`r`nFull details: " + $script:currentLogPath)
        $isoDetails.ToolTip = $status.ToolTip
    } else {
        $script:imageInfo = $e.Result
        $markers = @()
        if ($script:imageInfo.IsIso9660) { $markers += 'ISO 9660' }
        if ($script:imageInfo.HasElTorito) { $markers += 'El Torito' }
        if ($script:imageInfo.HasHybridMbr) { $markers += 'Hybrid MBR' }
        if (-not $markers.Count) { $markers = @('No recognized ISO/boot markers') }
        $isoDetails.Text = ('{0}  •  {1}  •  SHA-256 {2}' -f (Format-Size $script:imageInfo.Size),($markers -join ', '),$script:imageInfo.Sha256)
        Write-OperationLog 'SUCCESS' ('ISO inspection completed. Size={0}; markers={1}; SHA-256={2}' -f $script:imageInfo.Size,($markers -join ', '),$script:imageInfo.Sha256)
        $status.ToolTip = $script:currentLogPath
        $isoDetails.ToolTip = ($isoDetails.Text + "`r`nLog: " + $script:currentLogPath)
        $isoBox.ToolTip = $script:isoPath
        Update-PreflightStatus
    }
})

$browseButton.Add_Click({
    if ($inspectWorker.IsBusy -or $worker.IsBusy) { return }
    $dialog = New-Object Microsoft.Win32.OpenFileDialog
    $dialog.Title = 'Choose an ISO image'; $dialog.Filter = 'ISO image (*.iso)|*.iso|All files (*.*)|*.*'; $dialog.CheckFileExists = $true
    if ($dialog.ShowDialog($window)) {
        $script:isoPath = $dialog.FileName; $script:imageInfo = $null
        $isoBox.Text = $dialog.FileName; $isoBox.ToolTip = $dialog.FileName
        $isoDetails.Text = 'Inspecting ISO structure and computing SHA-256…'
        $script:inspectionPending = $true; $browseButton.IsEnabled = $false; $writeButton.IsEnabled = $false
        $progress.Value = 0; $progress.Visibility = [System.Windows.Visibility]::Visible
        try {
            $script:currentLogPath = $null
            [void](New-InspectionLog $dialog.FileName)
            $status.ToolTip = $script:currentLogPath
            $status.Text = 'Inspecting ISO… Log started.'
        } catch {
            $script:currentLogPath = $null
            $status.Text = 'Inspecting ISO… (could not create diagnostic log)'
            $status.ToolTip = $_.Exception.Message
        }
        $inspectWorker.RunWorkerAsync($dialog.FileName)
    }
})

$worker = New-Object System.ComponentModel.BackgroundWorker
$worker.WorkerReportsProgress = $true; $worker.WorkerSupportsCancellation = $true
$worker.add_DoWork({ param($sender,$e)
    $job = $e.Argument
    $letters = ($job.Disk.Letters -join ';')
    [Environment]::SetEnvironmentVariable(('UDW_VOLUME_LETTERS_' + $job.Disk.Number), $letters, 'Process')
    try {
        Write-OperationLog 'INFO' ('Writing image to physical disk {0}.' -f $job.Disk.Number)
        [UdwNative]::WriteImage([int]$job.Disk.Number,[string]$job.Path,[Action[long,long]]{param($done,$total)$sender.ReportProgress([int](($done*50)/$total),[pscustomobject]@{Done=$done;Total=$total;Stage='Writing'})},[Func[bool]]{return $sender.CancellationPending})
        Write-OperationLog 'INFO' 'Write phase completed; beginning read-back verification.'
        [UdwNative]::VerifyImage([int]$job.Disk.Number,[string]$job.Path,[Action[long,long]]{param($done,$total)$sender.ReportProgress(50+[int](($done*50)/$total),[pscustomobject]@{Done=$done;Total=$total;Stage='Verifying'})},[Func[bool]]{return $sender.CancellationPending})
        Write-OperationLog 'SUCCESS' 'Read-back verification passed; all image bytes match.'
    } catch {
        $failure = $_.Exception.GetBaseException()
        if ($failure -is [System.OperationCanceledException]) {
            Write-OperationLog 'CANCELLED' $failure.Message
            $e.Cancel = $true
        } else {
            Write-OperationLog 'ERROR' $failure.Message
            throw
        }
    }
    finally { [Environment]::SetEnvironmentVariable(('UDW_VOLUME_LETTERS_' + $job.Disk.Number),$null,'Process') }
})
$worker.add_ProgressChanged({ param($sender,$e)
    $progress.Value=[Math]::Min(100,[Math]::Max(0,$e.ProgressPercentage)); $progress.Visibility=[System.Windows.Visibility]::Visible
    $stage = if ($e.UserState.Stage -eq 'Verifying') { 'Verifying written data' } else { 'Writing image' }
    $stagePct = if ($e.UserState.Stage -eq 'Verifying') { [Math]::Max(0,$e.ProgressPercentage - 50) * 2 } else { [Math]::Min(100,$e.ProgressPercentage * 2) }
    $status.Text='{0}… {1}%  ({2} of {3})' -f $stage,[int]$stagePct,(Format-Size $e.UserState.Done),(Format-Size $e.UserState.Total)
})
$worker.add_RunWorkerCompleted({ param($sender,$e)
    $writeButton.IsEnabled=$true; $browseButton.IsEnabled=$true; $internalCheck.IsEnabled=$true
    Refresh-Drives
    $status.ToolTip = $script:currentLogPath
    if($e.Error){$status.Text='Write failed: '+$e.Error.Exception.GetBaseException().Message;[System.Windows.MessageBox]::Show($window,($status.Text + "`r`n`r`nLog: " + $script:currentLogPath),'Write failed',[System.Windows.MessageBoxButton]::OK,[System.Windows.MessageBoxImage]::Error)|Out-Null}
    elseif($e.Cancelled){$status.Text='Write cancelled. The disk may contain a partial image. Log saved.'}
    else{$progress.Value=100;$status.Text='Write and read-back verification succeeded. Log saved.';[System.Windows.MessageBox]::Show($window,('The image was written and verified successfully. You can safely eject the drive.`r`n`r`nLog: {0}' -f $script:currentLogPath),'Write complete',[System.Windows.MessageBoxButton]::OK,[System.Windows.MessageBoxImage]::Information)|Out-Null}
})

function Show-Confirmation($disk,[long]$imageSize){
    $confirmXaml=@'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml" Title="Confirm disk erase" Width="540" Height="340" ResizeMode="NoResize" WindowStartupLocation="CenterOwner" WindowStyle="None" AllowsTransparency="True" Background="Transparent" FontFamily="Segoe UI"><Border Margin="8" CornerRadius="24" Background="#29163D" BorderBrush="#BF83EA" BorderThickness="1.5" Padding="28"><Grid><Grid.RowDefinitions><RowDefinition Height="42"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="48"/><RowDefinition Height="*"/></Grid.RowDefinitions><TextBlock Text="Confirm disk erase" FontSize="24" FontWeight="Bold" Foreground="#F8ECFF"/><TextBlock x:Name="TargetInfo" Grid.Row="1" Margin="0,14,0,0" TextWrapping="Wrap" FontSize="16" Foreground="#F2E4FF"/><TextBlock x:Name="FileInfo" Grid.Row="2" Margin="0,12,0,10" TextWrapping="Wrap" FontSize="14" Foreground="#C7ACDC"/><TextBlock Grid.Row="3" Text="Type ERASE to confirm" FontSize="14" Foreground="#FFBCEB" VerticalAlignment="Center"/><Grid Grid.Row="4" VerticalAlignment="Bottom"><Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="150"/><ColumnDefinition Width="130"/></Grid.ColumnDefinitions><TextBox x:Name="EraseEntry" Height="42" FontSize="16" Padding="10" Background="#402757" Foreground="#FFF4FF" BorderBrush="#AA73D2" VerticalContentAlignment="Center"/><Button x:Name="Cancel" Grid.Column="1" Content="Cancel" Margin="12,0,8,0" Height="42" Foreground="#F5E8FF" Background="#4C3463" BorderBrush="#9A6BBC"/><Button x:Name="Confirm" Grid.Column="2" Content="Erase and write" Height="42" IsEnabled="False" FontWeight="SemiBold" Foreground="White" Background="#971AE3" BorderBrush="#D8ACFF"/></Grid></Grid></Border></Window>
'@
    $dialog=[System.Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader ([xml]$confirmXaml))); $dialog.Owner=$window
    $dialog.FindName('TargetInfo').Text=('This overwrites Disk {0}: {1} ({2}). All existing data on this drive will be erased.' -f $disk.Number,$disk.Name,(Format-Size $disk.Size))
    $dialog.FindName('FileInfo').Text=('Image: {0}  •  {1}`nSHA-256: {2}' -f [System.IO.Path]::GetFileName($script:isoPath),(Format-Size $imageSize),$script:imageInfo.Sha256)
    $entry=$dialog.FindName('EraseEntry'); $confirm=$dialog.FindName('Confirm'); $cancel=$dialog.FindName('Cancel')
    $entry.Add_TextChanged({$confirm.IsEnabled=($entry.Text -ceq 'ERASE')})
    $confirm.Add_Click({$dialog.DialogResult=$true;$dialog.Close()}); $cancel.Add_Click({$dialog.DialogResult=$false;$dialog.Close()})
    return [bool]$dialog.ShowDialog()
}

$writeButton.Add_Click({
    if(-not $driveCombo.SelectedItem){[System.Windows.MessageBox]::Show($window,'Select a target drive first.','Target required',[System.Windows.MessageBoxButton]::OK,[System.Windows.MessageBoxImage]::Warning)|Out-Null;return}
    if(-not $script:isoPath -or -not(Test-Path -LiteralPath $script:isoPath -PathType Leaf)){[System.Windows.MessageBox]::Show($window,'Choose a valid ISO image first.','Image required',[System.Windows.MessageBoxButton]::OK,[System.Windows.MessageBoxImage]::Warning)|Out-Null;return}
    if ($script:inspectionPending -or $null -eq $script:imageInfo) {[System.Windows.MessageBox]::Show($window,'Wait for the ISO preflight check to finish.','ISO check required',[System.Windows.MessageBoxButton]::OK,[System.Windows.MessageBoxImage]::Warning)|Out-Null;return}
    if ([System.IO.Path]::GetExtension($script:isoPath) -ine '.iso') {[System.Windows.MessageBox]::Show($window,'Choose a file with the .iso extension.','ISO image required',[System.Windows.MessageBoxButton]::OK,[System.Windows.MessageBoxImage]::Warning)|Out-Null;return}
    $selected=$driveCombo.SelectedItem.Tag; $fileSize=(Get-Item -LiteralPath $script:isoPath).Length
    if($fileSize -gt $selected.Size){[System.Windows.MessageBox]::Show($window,'The selected image is larger than the target drive.','Image too large',[System.Windows.MessageBoxButton]::OK,[System.Windows.MessageBoxImage]::Error)|Out-Null;return}
    if($fileSize -ne $script:imageInfo.Size){[System.Windows.MessageBox]::Show($window,'The ISO changed after it was inspected. Select it again to refresh the checksum and preflight results.','ISO changed',[System.Windows.MessageBoxButton]::OK,[System.Windows.MessageBoxImage]::Warning)|Out-Null;return}
    if(-not $selected.IsUsb -and -not $internalCheck.IsChecked){[System.Windows.MessageBox]::Show($window,'Enable “Show internal drives” before selecting an internal drive.','Internal drive hidden',[System.Windows.MessageBoxButton]::OK,[System.Windows.MessageBoxImage]::Warning)|Out-Null;return}
    if (-not $script:imageInfo.IsIso9660 -or -not ($script:imageInfo.HasElTorito -or $script:imageInfo.HasHybridMbr)) {
        $warning = if (-not $script:imageInfo.IsIso9660) { 'This file has no ISO 9660 signature' } else { 'No El Torito or hybrid MBR boot marker was found' }
        $warning += '. It may not be a bootable raw-write image. Continue anyway?'
        if ([System.Windows.MessageBox]::Show($window,$warning,'Image preflight warning',[System.Windows.MessageBoxButton]::YesNo,[System.Windows.MessageBoxImage]::Warning) -ne [System.Windows.MessageBoxResult]::Yes) { return }
    }
    if(-not(Show-Confirmation $selected $fileSize)){return}
    try { $script:currentLogPath = $null; [void](New-OperationLog $selected $script:isoPath $script:imageInfo) }
    catch {
        $script:currentLogPath = $null
        [System.Windows.MessageBox]::Show($window,('Could not create the operation log, so writing was cancelled.`r`n`r`n{0}' -f $_.Exception.Message),'Log unavailable',[System.Windows.MessageBoxButton]::OK,[System.Windows.MessageBoxImage]::Error)|Out-Null
        return
    }
    $status.ToolTip = $script:currentLogPath
    $progress.Value=0;$progress.Visibility=[System.Windows.Visibility]::Visible;$writeButton.IsEnabled=$false;$browseButton.IsEnabled=$false;$internalCheck.IsEnabled=$false;$status.Text='Preparing target drive…'
    $worker.RunWorkerAsync([pscustomobject]@{Disk=$selected;Path=$script:isoPath})
})

$window.Add_Loaded({Refresh-Drives})
$window.Add_Closing({if($worker.IsBusy -or $inspectWorker.IsBusy){$_.Cancel=$true;if($worker.IsBusy){$worker.CancelAsync()};[System.Windows.MessageBox]::Show($window,'Wait for the current operation to finish before closing.','Operation in progress',[System.Windows.MessageBoxButton]::OK,[System.Windows.MessageBoxImage]::Warning)|Out-Null}})
[void]$window.ShowDialog()


