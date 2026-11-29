#Requires -Version 5.1
<#
.SYNOPSIS
    Xiaoyi IoT 本机开发面板（Windows）：一键启动、停止后端和前端，并显示运行状态。

.DESCRIPTION
    后端运行在 WSL 发行版里的 Docker Engine 中，见 README「Windows 上的 Docker Engine」。
    - 启动后端：docker compose up -d。WSL 发行版和 Docker 随之启动。
    - 停止后端：docker compose stop 让各容器正常退出，再关闭 WSL 发行版。之后容器不会随 WSL 自动启动，
      要再用面板或 docker compose up -d 启动。
    - 启动前端：在最小化的命令行窗口中运行 npm run dev，前端日志显示在那个窗口里；关掉那个窗口也会停止前端。
    状态每 5 秒刷新一次。发行版没有运行时只查询，不会把它启动起来。关闭面板不会停止任何服务。

.PARAMETER ComposeFile
    Compose 文件，可用逗号分隔。默认是 API 主模型 + 本地兜底档位；换档位时传入对应的覆盖文件。

.PARAMETER CreateShortcut
    在桌面创建打开本面板的快捷方式，然后退出。同时给出的其他参数会写进快捷方式。

.EXAMPLE
    powershell -NoProfile -File scripts\dev-panel.ps1 -CreateShortcut

.EXAMPLE
    powershell -NoProfile -File scripts\dev-panel.ps1 -CreateShortcut -ComposeFile "compose.yaml,compose.retrieval-models.yaml"
#>
[CmdletBinding(PositionalBinding = $false)]
param(
    [string]$Distro = 'Ubuntu-24.04',
    [string[]]$ComposeFile = @('compose.yaml', 'compose.retrieval-api-fallback.yaml'),
    [int]$FrontendPort = 3000,
    [switch]$CreateShortcut
)

# 用 -File 运行（快捷方式就是这样）时，逗号分隔的列表作为一个字符串传进来，这里拆开。
$ComposeFile = @($ComposeFile | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$panelTitle = 'Xiaoyi IoT 开发环境'
$iconPath = Join-Path $PSScriptRoot 'dev-panel.ico'

if ($CreateShortcut) {
    $desktop = [Environment]::GetFolderPath('Desktop')
    $link = (New-Object -ComObject WScript.Shell).CreateShortcut((Join-Path $desktop "$panelTitle.lnk"))
    $link.TargetPath = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $extra = foreach ($key in 'Distro', 'ComposeFile', 'FrontendPort') {
        if ($PSBoundParameters.ContainsKey($key)) { "-$key `"$((Get-Variable $key -ValueOnly) -join ',')`"" }
    }
    $link.Arguments = (@("-NoProfile -STA -WindowStyle Hidden -File `"$PSCommandPath`"") + @($extra)) -join ' '
    $link.WorkingDirectory = Split-Path -Parent $PSScriptRoot
    $link.WindowStyle = 7   # 最小化启动：PowerShell 隐藏自己的窗口之前，只在任务栏上闪一下
    $link.Description = '启动、停止 Xiaoyi IoT 的后端（WSL 中的 Docker）和前端'
    if (Test-Path $iconPath) { $link.IconLocation = "$iconPath,0" }
    $link.Save()
    Write-Output "已创建快捷方式：$($link.FullName)"
    return
}

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase

# 只允许打开一个面板。再次打开时把已有的窗口切到前台。
$mutex = New-Object System.Threading.Mutex($false, 'Local\xiaoyi-dev-panel')
try { $owned = $mutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $owned = $true }
if (-not $owned) {
    $shown = $false
    try {
        Add-Type -Namespace XiaoyiDevPanel -Name Native -MemberDefinition @'
[DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr FindWindow(string className, string windowName);
[DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
[DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
[DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
'@
        $hwnd = [XiaoyiDevPanel.Native]::FindWindow([NullString]::Value, $panelTitle)
        if ($hwnd -ne [IntPtr]::Zero) {
            if ([XiaoyiDevPanel.Native]::IsIconic($hwnd)) { [void][XiaoyiDevPanel.Native]::ShowWindow($hwnd, 9) }
            $shown = [XiaoyiDevPanel.Native]::SetForegroundWindow($hwnd)
        }
    } catch { }
    if (-not $shown) {
        [void][System.Windows.MessageBox]::Show('开发环境面板已经打开了。如果刚关掉它，它可能还在后台做完上一个操作，请稍后再打开。', $panelTitle)
    }
    return
}

$cfg = @{
    Distro  = $Distro
    Repo    = Split-Path -Parent $PSScriptRoot
    Compose = @('compose') + @($ComposeFile | ForEach-Object { '-f'; $_ })
    Port    = $FrontendPort
    Marker  = 'xiaoyi-dev-panel'
}
$sync = [hashtable]::Synchronized(@{ Log = New-Object 'System.Collections.Concurrent.ConcurrentQueue[string]' })

# ---- 后台任务用的函数（也注入后台运行空间） ----

function Write-PanelLog([string]$Message) {
    $sync.Log.Enqueue(('{0:HH:mm:ss}  {1}' -f (Get-Date), $Message))
}

function Invoke-PanelWsl {
    # 运行 wsl.exe，返回 @{ Code = 退出码; Out = 标准输出各行 }。默认把输出（含标准错误）逐行写进日志，
    # -Quiet 时不写。超过 TimeoutSeconds 秒没结束就中止 wsl.exe，退出码记为 -1。
    param([string[]]$Arguments, [int]$TimeoutSeconds = 600, [switch]$Quiet)
    $psi = New-Object System.Diagnostics.ProcessStartInfo 'wsl.exe'
    $psi.Arguments = @($Arguments | ForEach-Object { if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ } }) -join ' '
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    $psi.EnvironmentVariables['WSL_UTF8'] = '1'   # wsl.exe 自己的输出默认是 UTF-16
    $process = [System.Diagnostics.Process]::Start($psi)
    $process.StandardInput.Close()
    $readers = @($process.StandardOutput, $process.StandardError)
    $reads = [System.Threading.Tasks.Task[]]@($readers[0].ReadLineAsync(), $readers[1].ReadLineAsync())
    $never = (New-Object 'System.Threading.Tasks.TaskCompletionSource[string]').Task
    $out = New-Object System.Collections.Generic.List[string]
    $open = 2
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    $timedOut = $false
    while ($open -gt 0) {
        $i = [System.Threading.Tasks.Task]::WaitAny($reads, 500)
        if ($i -lt 0) {
            if ([DateTime]::UtcNow -gt $deadline) { $timedOut = $true; break }
            continue
        }
        $line = $reads[$i].Result
        if ($null -eq $line) { $reads[$i] = $never; $open--; continue }
        $reads[$i] = $readers[$i].ReadLineAsync()
        $line = ($line -replace '\x1b\[[0-9;?]*[A-Za-z]', '').TrimEnd()
        if ($i -eq 0) { $out.Add($line) }
        # WSL 提示「localhost 代理不会镜像到 NAT 模式的 WSL」，与这里无关，略去。
        if (-not $Quiet -and $line -and $line -notmatch '^wsl: .*localhost') { Write-PanelLog "  $line" }
    }
    if ($timedOut -or -not $process.WaitForExit(10000)) {
        try { $process.Kill() } catch { }
        if (-not $Quiet) { Write-PanelLog "  命令超过 $TimeoutSeconds 秒没有结束，已中止。" }
        $code = -1
    } else {
        $code = $process.ExitCode
    }
    $process.Dispose()
    @{ Code = $code; Out = $out.ToArray() }
}

function Test-PanelDistroRunning {
    $r = Invoke-PanelWsl @('--list', '--running', '--quiet') -TimeoutSeconds 20 -Quiet
    [bool](@($r.Out) | Where-Object { $_.Trim() -eq $cfg.Distro })
}

function Test-PanelFrontendListening {
    $client = New-Object System.Net.Sockets.TcpClient
    try { $client.ConnectAsync('127.0.0.1', $cfg.Port).Wait(300) -and $client.Connected }
    catch { $false }
    finally { $client.Dispose() }
}

function Get-PanelFrontendProcess {
    # 面板启动前端时，命令行窗口的标题里带有标记，据此找到它。关掉面板再打开也能停止。
    @(Get-CimInstance Win32_Process -Filter "Name='cmd.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -like "*$($cfg.Marker)*" })
}

# ---- 后台任务 ----

$jobs = @{}
$jobs.Status = @'
$s = @{ Running = $false; DockerUp = $false; Services = @(); FrontendUp = $false; FrontendOurs = $false }
$s.Running = Test-PanelDistroRunning
if ($s.Running) {
    $r = Invoke-PanelWsl (@('-d', $cfg.Distro, '--cd', $cfg.Repo, '--exec', 'docker') + $cfg.Compose + @('ps', '-a', '--format', 'json')) -TimeoutSeconds 30 -Quiet
    if ($r.Code -eq 0) {
        $s.DockerUp = $true
        $s.Services = @(foreach ($line in $r.Out) {
            $text = $line.Trim()
            if ($text.StartsWith('{') -or $text.StartsWith('[')) { foreach ($item in @($text | ConvertFrom-Json)) { $item } }
        })
    }
}
$s.FrontendUp = Test-PanelFrontendListening
$s.FrontendOurs = @(Get-PanelFrontendProcess).Count -gt 0
$s
'@

$jobs.StartBackend = @'
Write-PanelLog '启动后端：Docker 和全部容器。从停止状态启动要半分钟到一分钟……'
$r = Invoke-PanelWsl (@('-d', $cfg.Distro, '--cd', $cfg.Repo, '--exec', 'docker') + $cfg.Compose + @('up', '-d')) -TimeoutSeconds 1800
if ($r.Code -eq 0) { Write-PanelLog '后端容器已启动。健康检查全部通过前，状态显示为「部分就绪」。' }
else { Write-PanelLog "后端启动失败（退出码 $($r.Code)），原因见上面的输出。" }
'@

$jobs.StopBackend = @'
if (-not (Test-PanelDistroRunning)) { Write-PanelLog '后端本来就没有运行。'; return }
Write-PanelLog '停止后端：先让全部容器正常退出……'
$r = Invoke-PanelWsl (@('-d', $cfg.Distro, '--cd', $cfg.Repo, '--exec', 'docker') + $cfg.Compose + @('stop')) -TimeoutSeconds 180
if ($r.Code -ne 0) { Write-PanelLog "docker compose stop 没有正常结束（退出码 $($r.Code)），仍然关闭发行版。" }
[void](Invoke-PanelWsl @('--terminate', $cfg.Distro) -TimeoutSeconds 60 -Quiet)
if (Test-PanelDistroRunning) { Write-PanelLog "WSL 发行版 $($cfg.Distro) 没有关掉，可以在 PowerShell 中运行 wsl --shutdown。" }
else { Write-PanelLog "已关闭 WSL 发行版 $($cfg.Distro)，后端已停止。" }
'@

$jobs.StartFrontend = @'
if (Test-PanelFrontendListening) { Write-PanelLog "前端已经在运行：http://127.0.0.1:$($cfg.Port)"; return }
if (@(Get-PanelFrontendProcess).Count -gt 0) { Write-PanelLog '前端窗口已经打开，正在启动，请稍等。'; return }
$windowTitle = "Xiaoyi 前端 [$($cfg.Marker)] 关闭此窗口即停止"
Start-Process -FilePath $env:ComSpec -ArgumentList "/k title $windowTitle & npm run dev" -WorkingDirectory $cfg.Repo -WindowStyle Minimized
Write-PanelLog '已启动前端（npm run dev）。它在任务栏上的「Xiaoyi 前端」窗口里运行，前端日志在那里。'
'@

$jobs.StopFrontend = @'
$procs = @(Get-PanelFrontendProcess)
if ($procs.Count -eq 0) {
    if (Test-PanelFrontendListening) { Write-PanelLog "端口 $($cfg.Port) 上的前端不是从这个面板启动的，请在启动它的终端里按 Ctrl+C 停止。" }
    else { Write-PanelLog '前端没有在运行。' }
    return
}
foreach ($p in $procs) { $null = & taskkill.exe /PID $p.ProcessId /T /F 2>&1 }
$deadline = (Get-Date).AddSeconds(10)
while ((Test-PanelFrontendListening) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 300 }
if (Test-PanelFrontendListening) { Write-PanelLog "已结束前端窗口，但端口 $($cfg.Port) 仍被占用。" }
else { Write-PanelLog '前端已停止。' }
'@

$jobs.StartAll = "& {`n$($jobs.StartFrontend)`n}`n& {`n$($jobs.StartBackend)`n}"
$jobs.StopAll = "& {`n$($jobs.StopFrontend)`n}`n& {`n$($jobs.StopBackend)`n}"

$jobLabels = @{
    StartAll      = '正在全部启动……'
    StopAll       = '正在全部停止……'
    StartBackend  = '正在启动后端……'
    StopBackend   = '正在停止后端……'
    StartFrontend = '正在启动前端……'
    StopFrontend  = '正在停止前端……'
}

$iss = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
foreach ($name in 'sync', 'cfg') {
    $iss.Variables.Add((New-Object System.Management.Automation.Runspaces.SessionStateVariableEntry($name, (Get-Variable $name -ValueOnly), '')))
}
foreach ($name in 'Write-PanelLog', 'Invoke-PanelWsl', 'Test-PanelDistroRunning', 'Test-PanelFrontendListening', 'Get-PanelFrontendProcess') {
    $iss.Commands.Add((New-Object System.Management.Automation.Runspaces.SessionStateFunctionEntry($name, (Get-Item "function:$name").Definition)))
}
$pool = [runspacefactory]::CreateRunspacePool(1, 2, $iss, $Host)
$pool.Open()

function Start-PanelJob([string]$Script) {
    $ps = [powershell]::Create()
    $ps.RunspacePool = $pool
    [void]$ps.AddScript($Script)
    @{ PS = $ps; Handle = $ps.BeginInvoke() }
}

function Complete-PanelJob($Job) {
    # 返回任务的最后一个输出和出错信息。
    $result = $null
    $errors = New-Object System.Collections.Generic.List[string]
    try {
        $output = $Job.PS.EndInvoke($Job.Handle)
        if ($output.Count -gt 0) { $result = $output[$output.Count - 1] }
    } catch {
        $errors.Add($_.Exception.GetBaseException().Message)
    }
    foreach ($e in $Job.PS.Streams.Error) { $errors.Add("$e") }
    $Job.PS.Dispose()
    @{ Result = $result; Errors = $errors.ToArray() }
}

# ---- 界面 ----

[xml]$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Xiaoyi IoT 开发环境" Width="680" Height="760" MinWidth="600" MinHeight="560"
        WindowStartupLocation="CenterScreen" Background="#F5F6F8"
        FontFamily="Microsoft YaHei UI" FontSize="13">
  <Window.Resources>
    <ControlTemplate x:Key="RoundButton" TargetType="Button">
      <Border x:Name="Bd" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
              BorderThickness="1" CornerRadius="6" Padding="{TemplateBinding Padding}" SnapsToDevicePixels="True">
        <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
      </Border>
      <ControlTemplate.Triggers>
        <Trigger Property="IsMouseOver" Value="True">
          <Setter TargetName="Bd" Property="Opacity" Value="0.85"/>
        </Trigger>
        <Trigger Property="IsPressed" Value="True">
          <Setter TargetName="Bd" Property="Opacity" Value="0.7"/>
        </Trigger>
        <Trigger Property="IsEnabled" Value="False">
          <Setter TargetName="Bd" Property="Opacity" Value="0.4"/>
        </Trigger>
      </ControlTemplate.Triggers>
    </ControlTemplate>
    <Style TargetType="Button">
      <Setter Property="Template" Value="{StaticResource RoundButton}"/>
      <Setter Property="Background" Value="White"/>
      <Setter Property="BorderBrush" Value="#D0D5DD"/>
      <Setter Property="Foreground" Value="#344054"/>
      <Setter Property="Padding" Value="14,5"/>
      <Setter Property="Margin" Value="8,0,0,0"/>
      <Setter Property="MinWidth" Value="60"/>
      <Setter Property="Cursor" Value="Hand"/>
    </Style>
    <Style x:Key="Big" TargetType="Button" BasedOn="{StaticResource {x:Type Button}}">
      <Setter Property="Padding" Value="20,9"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
    </Style>
    <Style x:Key="Primary" TargetType="Button" BasedOn="{StaticResource Big}">
      <Setter Property="Background" Value="#2563EB"/>
      <Setter Property="BorderBrush" Value="#2563EB"/>
      <Setter Property="Foreground" Value="White"/>
    </Style>
    <Style x:Key="Danger" TargetType="Button" BasedOn="{StaticResource Big}">
      <Setter Property="Foreground" Value="#B42318"/>
      <Setter Property="BorderBrush" Value="#FDA29B"/>
    </Style>
    <Style x:Key="Card" TargetType="Border">
      <Setter Property="Background" Value="White"/>
      <Setter Property="BorderBrush" Value="#E4E7EC"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="CornerRadius" Value="8"/>
    </Style>
  </Window.Resources>

  <Grid Margin="20,16">
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="*"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="120"/>
    </Grid.RowDefinitions>

    <StackPanel Grid.Row="0">
      <TextBlock Text="Xiaoyi IoT 开发环境" FontSize="20" FontWeight="SemiBold" Foreground="#101828"/>
      <TextBlock Margin="0,4,0,0" Foreground="#667085" TextWrapping="Wrap"
                 Text="后端在 WSL 的 Docker 中运行，前端在本机运行。关闭这个窗口不会停止服务。"/>
    </StackPanel>

    <DockPanel Grid.Row="1" Margin="0,16,0,0" LastChildFill="False">
      <Button x:Name="BtnStartAll" Style="{StaticResource Primary}" Content="全部启动" Margin="0"/>
      <Button x:Name="BtnStopAll" Style="{StaticResource Danger}" Content="全部停止"/>
      <Button x:Name="BtnOpenWeb" Style="{StaticResource Big}" Content="打开网页"/>
      <StackPanel x:Name="BusyPanel" DockPanel.Dock="Right" Orientation="Horizontal"
                  VerticalAlignment="Center" Visibility="Collapsed">
        <ProgressBar IsIndeterminate="True" Width="70" Height="4" Margin="0,0,8,0"/>
        <TextBlock x:Name="BusyText" Foreground="#475467"/>
      </StackPanel>
    </DockPanel>

    <Border Grid.Row="2" Style="{StaticResource Card}" Margin="0,16,0,0" Padding="16,12">
      <Grid>
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="Auto"/>
          <ColumnDefinition Width="*"/>
          <ColumnDefinition Width="Auto"/>
        </Grid.ColumnDefinitions>
        <Grid.RowDefinitions>
          <RowDefinition Height="Auto"/>
          <RowDefinition Height="Auto"/>
          <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>

        <Ellipse x:Name="BackendDot" Grid.Row="0" Grid.Column="0" Width="10" Height="10" Margin="0,0,12,0"
                 Fill="#98A2B3" VerticalAlignment="Center"/>
        <StackPanel Grid.Row="0" Grid.Column="1" VerticalAlignment="Center">
          <TextBlock Text="后端（WSL 中的 Docker）" FontWeight="SemiBold" Foreground="#101828"/>
          <TextBlock x:Name="BackendStatus" Text="正在检查……" Foreground="#667085" Margin="0,2,0,0" TextWrapping="Wrap"/>
        </StackPanel>
        <StackPanel Grid.Row="0" Grid.Column="2" Orientation="Horizontal" VerticalAlignment="Center">
          <Button x:Name="BtnStartBackend" Content="启动"/>
          <Button x:Name="BtnStopBackend" Content="停止"/>
        </StackPanel>

        <Border Grid.Row="1" Grid.ColumnSpan="3" Height="1" Background="#EAECF0" Margin="0,12"/>

        <Ellipse x:Name="FrontendDot" Grid.Row="2" Grid.Column="0" Width="10" Height="10" Margin="0,0,12,0"
                 Fill="#98A2B3" VerticalAlignment="Center"/>
        <StackPanel Grid.Row="2" Grid.Column="1" VerticalAlignment="Center">
          <TextBlock Text="前端（npm run dev）" FontWeight="SemiBold" Foreground="#101828"/>
          <TextBlock x:Name="FrontendStatus" Text="正在检查……" Foreground="#667085" Margin="0,2,0,0" TextWrapping="Wrap"/>
        </StackPanel>
        <StackPanel Grid.Row="2" Grid.Column="2" Orientation="Horizontal" VerticalAlignment="Center">
          <Button x:Name="BtnStartFrontend" Content="启动"/>
          <Button x:Name="BtnStopFrontend" Content="停止"/>
        </StackPanel>
      </Grid>
    </Border>

    <Border Grid.Row="3" Style="{StaticResource Card}" Margin="0,12,0,0">
      <DockPanel>
        <TextBlock DockPanel.Dock="Top" Text="容器" FontWeight="SemiBold" Foreground="#101828" Margin="16,12,16,4"/>
        <Grid Margin="8,0,8,8">
          <ListView x:Name="ServiceList" BorderThickness="0" Background="Transparent"
                    ScrollViewer.HorizontalScrollBarVisibility="Disabled">
            <ListView.View>
              <GridView>
                <GridViewColumn Header="服务" Width="120" DisplayMemberBinding="{Binding Service}"/>
                <GridViewColumn Header="说明" Width="140" DisplayMemberBinding="{Binding Label}"/>
                <GridViewColumn Header="状态" Width="106" DisplayMemberBinding="{Binding State}"/>
                <GridViewColumn Header="详情" Width="200" DisplayMemberBinding="{Binding Detail}"/>
              </GridView>
            </ListView.View>
          </ListView>
          <TextBlock x:Name="ServiceEmpty" Text="正在检查……" Foreground="#98A2B3"
                     HorizontalAlignment="Center" VerticalAlignment="Center"/>
        </Grid>
      </DockPanel>
    </Border>

    <TextBlock Grid.Row="4" Text="日志" FontWeight="SemiBold" Foreground="#101828" Margin="2,12,0,6"/>
    <TextBox x:Name="LogBox" Grid.Row="5" IsReadOnly="True" TextWrapping="Wrap"
             VerticalScrollBarVisibility="Auto" FontFamily="Consolas, Microsoft YaHei UI" FontSize="12"
             Background="White" BorderBrush="#E4E7EC" Padding="8,6"/>
  </Grid>
</Window>
'@

$window = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $xaml))
$window.Height = [Math]::Min($window.Height, [System.Windows.SystemParameters]::WorkArea.Height - 20)
if (Test-Path $iconPath) {
    try { $window.Icon = [System.Windows.Media.Imaging.BitmapFrame]::Create([Uri]$iconPath) } catch { }
}
$ui = @{}
foreach ($name in 'BtnStartAll', 'BtnStopAll', 'BtnOpenWeb', 'BusyPanel', 'BusyText', 'BackendDot', 'BackendStatus',
    'BtnStartBackend', 'BtnStopBackend', 'FrontendDot', 'FrontendStatus', 'BtnStartFrontend', 'BtnStopFrontend',
    'ServiceList', 'ServiceEmpty', 'LogBox') {
    $ui[$name] = $window.FindName($name)
}
$brushes = @{}
$converter = New-Object System.Windows.Media.BrushConverter
foreach ($pair in @{ Green = '#12B76A'; Orange = '#F79009'; Gray = '#98A2B3' }.GetEnumerator()) {
    $brushes[$pair.Key] = $converter.ConvertFromString($pair.Value)
}

$serviceLabels = @{
    'backend'          = '后端 API'
    'iot-mcp'          = 'IoT MCP 服务'
    'mqtt'             = 'MQTT Broker'
    'qdrant'           = '向量数据库'
    'toxiproxy'        = '设备网络故障注入'
    'esp32-ota'        = '固件 OTA 服务'
    'retrieval-models' = '本地检索模型'
}

function Get-PanelServiceLabel([string]$Name) {
    if ($serviceLabels.ContainsKey($Name)) { $serviceLabels[$Name] }
    elseif ($Name -match '^esp32-\d+$') { 'ESP32 设备（QEMU）' }
    else { '' }
}

function Get-PanelStateText($Service) {
    switch ($Service.State) {
        'running' {
            switch ($Service.Health) {
                'healthy' { '运行中 · 健康' }
                'starting' { '运行中 · 检查中' }
                'unhealthy' { '运行中 · 不健康' }
                default { '运行中' }
            }
        }
        'exited' { '已停止' }
        'restarting' { '重启中' }
        'created' { '未启动' }
        'paused' { '已暂停' }
        default { [string]$Service.State }
    }
}

function ConvertTo-PanelDuration([string]$Text) {
    # Docker 的时长写法（go-units HumanDuration）换成中文。
    $t = $Text -replace 'Less than a second', '不到 1 秒' -replace 'About a minute', '约 1 分钟' -replace 'About an hour', '约 1 小时'
    $t = $t -replace '(\d+) seconds?', '$1 秒' -replace '(\d+) minutes?', '$1 分钟' -replace '(\d+) hours?', '$1 小时'
    $t -replace '(\d+) days?', '$1 天' -replace '(\d+) weeks?', '$1 周' -replace '(\d+) months?', '$1 个月' -replace '(\d+) years?', '$1 年'
}

function Get-PanelDetailText($Service) {
    $status = [string]$Service.Status
    $parts = @()
    if ($status -match '^Up (.+?)(?: \((?:healthy|unhealthy|health: starting|Paused)\))?$') {
        $since = ConvertTo-PanelDuration $Matches[1]
        $parts += if ($since -match '^\d') { "已运行 $since" } else { "已运行$since" }
    } elseif ($status -match '^(?:Exited|Restarting) \((-?\d+)\) (.+) ago$') {
        $parts += "退出码 $($Matches[1])，$(ConvertTo-PanelDuration $Matches[2])前"
    } elseif ($status -and $status -ne 'Created') {
        $parts += $status
    }
    if ($Service.State -eq 'running') {
        $ports = @($Service.Publishers | Where-Object { $_.PublishedPort -gt 0 } | ForEach-Object { $_.PublishedPort } | Sort-Object -Unique)
        if ($ports.Count) { $parts += '端口 ' + ($ports -join '、') }
    }
    $parts -join ' · '
}

# Job：正在运行的启动/停止任务；StatusJob：正在进行的状态查询；Pending：等状态查询结束后再开始的任务。
$state = @{ Job = $null; JobName = $null; StatusJob = $null; Pending = $null; Tick = 1000; Status = $null; LastStatusError = $null }

function Show-PanelStatus($s) {
    $state.Status = $s
    $services = @($s.Services)
    if (-not $s.Running) {
        $dot = 'Gray'; $text = '已停止'
    } elseif (-not $s.DockerUp) {
        $dot = 'Orange'; $text = 'WSL 已启动，Docker 正在启动……'
    } else {
        $total = $services.Count
        $up = @($services | Where-Object { $_.State -eq 'running' }).Count
        $checked = @($services | Where-Object { $_.Health })
        $healthy = @($checked | Where-Object { $_.Health -eq 'healthy' }).Count
        if ($up -eq 0) {
            $dot = 'Gray'; $text = 'Docker 已启动，容器没有运行。点「启动」运行容器。'
        } elseif ($up -eq $total -and $healthy -eq $checked.Count) {
            $dot = 'Green'; $text = "运行中：$up/$total 个容器，健康检查 $healthy/$($checked.Count) 通过"
        } else {
            $dot = 'Orange'; $text = "部分就绪：$up/$total 个容器在运行，健康检查 $healthy/$($checked.Count) 通过"
        }
    }
    $ui.BackendDot.Fill = $brushes[$dot]
    $ui.BackendStatus.Text = $text

    $url = "http://127.0.0.1:$($cfg.Port)"
    if ($s.FrontendUp) {
        $ui.FrontendDot.Fill = $brushes.Green
        $ui.FrontendStatus.Text = if ($s.FrontendOurs) { "运行中：$url" } else { "运行中：$url（不是从面板启动的，要在启动它的终端里按 Ctrl+C 停止）" }
    } elseif ($s.FrontendOurs) {
        $ui.FrontendDot.Fill = $brushes.Orange
        $ui.FrontendStatus.Text = "正在启动，端口 $($cfg.Port) 还没有响应。一直这样的话，看任务栏上「Xiaoyi 前端」窗口里的报错。"
    } else {
        $ui.FrontendDot.Fill = $brushes.Gray
        $ui.FrontendStatus.Text = '未运行'
    }

    $sorted = @($services | Sort-Object @{ Expression = { $_.Service -match '^esp32-\d+$' } }, Service)
    $rows = @(foreach ($svc in $sorted) {
            [pscustomobject]@{
                Service = $svc.Service
                Label   = Get-PanelServiceLabel $svc.Service
                State   = Get-PanelStateText $svc
                Detail  = Get-PanelDetailText $svc
            }
        })
    $ui.ServiceList.ItemsSource = $rows
    $ui.ServiceEmpty.Visibility = if ($rows.Count) { 'Collapsed' } else { 'Visible' }
    $ui.ServiceEmpty.Text = if (-not $s.Running) { '后端没有运行。' } elseif (-not $s.DockerUp) { 'Docker 正在启动……' } else { '没有容器。点「启动」创建并运行容器。' }
}

function Update-PanelButtons {
    $busy = [bool]($state.Job -or $state.Pending)
    $s = $state.Status
    $backendOn = [bool]($s -and $s.Running)
    $frontendOn = [bool]($s -and ($s.FrontendUp -or $s.FrontendOurs))
    $ui.BtnStartAll.IsEnabled = -not $busy
    $ui.BtnStopAll.IsEnabled = (-not $busy) -and ($backendOn -or $frontendOn)
    $ui.BtnStartBackend.IsEnabled = -not $busy
    $ui.BtnStopBackend.IsEnabled = (-not $busy) -and $backendOn
    $ui.BtnStartFrontend.IsEnabled = (-not $busy) -and (-not $frontendOn)
    $ui.BtnStopFrontend.IsEnabled = (-not $busy) -and [bool]($s -and $s.FrontendOurs)
    $ui.BtnOpenWeb.IsEnabled = [bool]($s -and $s.FrontendUp)
    $ui.BusyPanel.Visibility = if ($busy) { 'Visible' } else { 'Collapsed' }
    $ui.BusyText.Text = if ($state.Job) { $jobLabels[$state.JobName] } elseif ($state.Pending) { $jobLabels[$state.Pending] } else { '' }
}

function Request-PanelAction([string]$Name) {
    if ($state.Job -or $state.Pending) { return }
    $state.Pending = $Name
    Update-PanelButtons
}

$ui.BtnStartAll.Add_Click({ Request-PanelAction 'StartAll' })
$ui.BtnStopAll.Add_Click({ Request-PanelAction 'StopAll' })
$ui.BtnStartBackend.Add_Click({ Request-PanelAction 'StartBackend' })
$ui.BtnStopBackend.Add_Click({ Request-PanelAction 'StopBackend' })
$ui.BtnStartFrontend.Add_Click({ Request-PanelAction 'StartFrontend' })
$ui.BtnStopFrontend.Add_Click({ Request-PanelAction 'StopFrontend' })
$ui.BtnOpenWeb.Add_Click({
        try { Start-Process "http://127.0.0.1:$($cfg.Port)" } catch { Write-PanelLog "打不开浏览器：$($_.Exception.Message)" }
    })

$timer = New-Object System.Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromMilliseconds(400)
$timer.Add_Tick({
        try {
            $line = $null
            $lines = New-Object System.Collections.Generic.List[string]
            while ($sync.Log.TryDequeue([ref]$line)) { $lines.Add($line) }
            if ($lines.Count) {
                $ui.LogBox.AppendText(($lines -join "`r`n") + "`r`n")
                if ($ui.LogBox.Text.Length -gt 200000) { $ui.LogBox.Text = $ui.LogBox.Text.Substring(100000) }
                $ui.LogBox.ScrollToEnd()
            }
            if ($state.Job -and $state.Job.Handle.IsCompleted) {
                $done = Complete-PanelJob $state.Job
                foreach ($e in $done.Errors) { Write-PanelLog "出错：$e" }
                $state.Job = $null
                $state.JobName = $null
                $state.Tick = 1000
            }
            if ($state.StatusJob -and $state.StatusJob.Handle.IsCompleted) {
                $done = Complete-PanelJob $state.StatusJob
                $state.StatusJob = $null
                # 状态查询每 5 秒一次，同样的错误只记一次。
                $message = $done.Errors -join '；'
                if ($message -and $message -ne $state.LastStatusError) { Write-PanelLog "查询状态出错：$message" }
                $state.LastStatusError = $message
                if ($done.Result -is [hashtable]) { Show-PanelStatus $done.Result }
            }
            # 新任务等状态查询结束再开始，停止任务运行时也不查询：查询可能把刚关掉的发行版又启动起来。
            # 启动任务运行时照常查询，好显示启动进度。
            if ($state.Pending -and -not $state.StatusJob) {
                $state.JobName = $state.Pending
                $state.Pending = $null
                $state.Job = Start-PanelJob $jobs[$state.JobName]
            }
            $state.Tick++
            $canPoll = -not $state.Job -or $state.JobName -like 'Start*'
            if ($canPoll -and -not $state.Pending -and -not $state.StatusJob -and $state.Tick -ge 12) {
                $state.Tick = 0
                $state.StatusJob = Start-PanelJob $jobs.Status
            }
            Update-PanelButtons
        } catch {
            Write-PanelLog "面板出错：$($_.Exception.Message)"
        }
    })

$window.Add_ContentRendered({
        # 快捷方式设为最小化启动时，Windows 可能把这个窗口也最小化，这里还原。
        if ($window.WindowState -eq 'Minimized') { $window.WindowState = 'Normal' }
        [void]$window.Activate()
    })

$window.Add_Closing({
        param($sender, $e)
        if ($state.Job -or $state.Pending) {
            $label = if ($state.Job) { $jobLabels[$state.JobName] } else { $jobLabels[$state.Pending] }
            $answer = [System.Windows.MessageBox]::Show("「$($label.TrimEnd('…'))」还没有完成。关闭窗口后，它会在后台继续做完。确定关闭吗？", $panelTitle, 'YesNo', 'Question')
            if ($answer -ne 'Yes') { $e.Cancel = $true }
        }
    })

Write-PanelLog "面板已打开。仓库：$($cfg.Repo)；WSL 发行版：$($cfg.Distro)"
Update-PanelButtons
$timer.Start()
[void]$window.ShowDialog()
$timer.Stop()

# 关窗时没做完的操作在后台做完：等状态查询结束，再开始已请求的操作，然后等它完成。
if ($state.Pending) {
    if ($state.StatusJob) { [void](Complete-PanelJob $state.StatusJob); $state.StatusJob = $null }
    $state.Job = Start-PanelJob $jobs[$state.Pending]
}
if ($state.Job) { [void](Complete-PanelJob $state.Job) }
if ($state.StatusJob) { $state.StatusJob.PS.Stop() }
$pool.Close()
$mutex.ReleaseMutex()
