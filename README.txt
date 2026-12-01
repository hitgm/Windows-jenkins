# Assets maintenance for Jenkins

Target: E:\work\sro_svn\server\server_dev\Assets
Entry point: jenkins\maintain-assets.bat
Helper: jenkins\maintain-assets.ps1 (Windows PowerShell 4.0 or later)

Commands:
  maintain-assets.bat Check
  maintain-assets.bat Status
  maintain-assets.bat Stop
  maintain-assets.bat Start
  maintain-assets.bat Restart
  maintain-assets.bat Update-Restart
  maintain-assets.bat Sync-Time

Default action is Check. Check validates XML, file names, delays, and source executables only.
It performs no HTTP requests, writes, process operations, or SVN update.
Update-Restart = preflight + stop + SVN update + Assets\copy.bat + fresh token + copy to temp + launch + process observation.
UPDATE_SVN=false skips the SVN operation during Update-Restart.
MAINT_ACTION can supply the action when no positional action is given.
ASSETS_DIR can override the deployment root. It must contain config.xml and pathlist.xml.
HEADLESS=true allows Session 0. Default rejects startup in Session 0 because desktop windows are required.

Jenkins Freestyle / Execute Windows batch command:
  @echo off
  chcp 65001 >nul
  set "ASSETS_DIR=E:\work\sro_svn\server\server_dev\Assets"
  call "%ASSETS_DIR%\jenkins\maintain-assets.bat" "%MAINT_ACTION%"
  exit /b %errorlevel%

Use choice parameter MAINT_ACTION: Check, Status, Update-Restart, Restart, Stop, Start, Sync-Time.
Use boolean UPDATE_SVN, default true. Disable concurrent builds.
Bind the job to the machine holding this Assets directory.
SVN CLI must be on the Agent PATH; configure SVN access for that Windows account.
Run the Agent in the logged-on desktop session to see application windows.
Keep the Agent and server processes at compatible account/elevation levels.
Do not run simultaneous manual ServerManage operations.
Stop the existing Assets watchdog with watchdog\watchdog.bat stop and wait for it to exit.
No automatic watchdog resume is performed.
The process-name/path detection covers the existing absolute-path watchdog.bat launch;
verify separately if a watchdog was launched with relative paths or by a different supervisor.
ServerManage itself remains running; updating its EXE while open may fail and will stop deployment.

Observed binary SHA256:
8E3FFFF38A5A29A17F19AE4E48C811797A7AD9DFA4F4AAEC53ED9726B541B5E9
Native PE x64 / wxWidgets. No ServerManage source was found.
Relevant static analysis (preferred image base, not runtime addresses):
0x140052100: read pathlist.xml/config/open/file, path and sleep.
0x140052470: copy executable and optional PDB to temp, create process,
             working directory .\ and command-line format %s %s (EXE and input token).
0x140052BD0 and 0x140052F40: read close list, match deployment process paths,
                           forcibly terminate matching processes.
Existing close-pseudocode.cpp and close-disasm.txt were checked against binary hash.

The helper reproduces these core operations directly; it does not click menus,
patch the EXE, bypass token authorization, or invoke speculative HTTP endpoints.
Token URL is read from config/global/verifyurl. Response must be one printable
ASCII token (no whitespace, quotes, backslashes, JSON, or HTML). If the actual
response format differs, the script fails before stopping and must be adjusted.
Token is not printed or passed through cmd.exe. It is an EXE command-line argument
as in ServerManage, so privileged process-inspection tools may still read it.

Stop uses forced process termination, matching the analyzed manager.
It is not a newly implemented graceful database/save shutdown.
It limits targets to listed names whose executable path is inside this Assets tree.
Unreadable matching process paths cause failure rather than guessing.
The complete open list is required; missing EXEs are not silently skipped.
At analysis time idipserver.exe was present in open/file but absent from Assets.
Supply it or explicitly remove its entry if that service is not used.

SVN conflicts fail the job. No automatic revert, conflict overwrite, rollback,
or restart after a failed update occurs. Already launched processes remain running
if a later launch fails; inspect logs before retrying.
A 20-second observation of exact executable paths is provided; it proves process
survival only, not login, network, database, or full business readiness.
Script progress goes directly to Jenkins. Server GUI output is separate;
use each application's Assets\log files for its runtime log.
No stop, start, update or token request was performed during implementation.

One-time time synchronization:
  maintain-assets.bat Sync-Time
Optional Jenkins string parameter/environment variable TIME_SERVER selects a DNS
hostname or IPv4 NTP server; default is time.windows.com. Outbound UDP 123 is required.
Sync-Time requires an elevated administrator Agent and can also run in Session 0.
It uses w32tm /stripchart /dataonly for five offset samples (at least three must be valid), sets the clock once using
Set-Date, then queries five more samples (at least three valid) to verify an offset within two seconds.
It does not start/enable W32Time, change its peers, enable automatic time sync,
change the time zone, read server XML, fetch a startup token, or restart servers.
A timeout, invalid samples, insufficient permissions, or failed verification returns 1.
This feature corrects the Agent machine's clock, not the Jenkins controller's clock.

Native w32tm failures are reported as ASCII exit/error codes to avoid localized-output encoding problems. The /rdtsc parameter is not required.

Compatibility target:
  Windows 11 x64: Windows PowerShell 5.1
  Windows Server 2019 x64: Windows PowerShell 5.1
  Windows Server 2012 R2 x64: Windows PowerShell 4.0, .NET Framework 4.5.1 or later
The BAT explicitly selects native 64-bit Windows PowerShell and checks version >=4.0.
The helper uses PowerShell 4.0-compatible syntax and .NET 4.5-era APIs; PowerShell 7
and a WMF 5.1 upgrade are not required. It does not require w32tm /rdtsc.
Desktop windows still require Desktop Experience and an Agent in a logged-on
interactive session. Headless mode does not establish GUI application compatibility
with Server Core. Application EXE/JVM/SVN runtime requirements are separate.
Validation is local syntax/configuration and mocked NTP parsing only; no claim of
live execution on all three operating systems is made.

Transient NTP timeouts or missing samples are retried up to three total attempts, with two seconds between attempts. Verification uses the same retry policy. If all verification attempts fail after Set-Date, the job explicitly reports that the clock was already set but verification could not complete; it still returns failure. No second clock adjustment or rollback is performed by a retry.

Clock fix relative-v1: Set-Date -Adjust applies the measured offset to the current time at execution, avoiding a stale timestamp. The log subtracts Stopwatch elapsed time to report the actual clock step, and rejects a mismatch over one second. NTP verification remains mandatory. Script path and clock-fix revision are logged to help detect stale remote copies. BAT defaults TIME_SERVER to time.windows.com, preserves the PowerShell exit code, and checks the helper file exists.

Network diagnostics relative-v2-netdiag: keep the original hostname query first. Only after a transient failure, resolve IPv4 addresses from the same TIME_SERVER (5-second lookup limit) and try those addresses within the existing three-attempt bound. Log query targets, detected endpoints, sample counts and error codes. No alternate time provider, firewall, time-service or DNS configuration is changed. Persistent UDP 123 filtering or an unreachable NTP service still causes failure before clock adjustment. Server 2012 R2 passed the user's live test on relative-v1; the new fallback is covered by mocked tests, not a new live OS test.

Sampling relative-v3-samples: request five samples per query and require at least three valid offsets within a two-second spread. Partial timeout rows are ignored only when enough valid samples remain. Use the median (average of the two central values for four valid samples). Apply this rule before adjustment and during verification. Fewer than three valid samples still fails/retries. No samples are pooled across separate queries or clock adjustments.

Current policy relative-v4-pooled supersedes the v3 no-pooling rule: within one Get-TimeOffset invocation, collect at least three offsets from the same endpoint across at most three five-sample queries. Pin retries to an IPv4 endpoint once it returns valid samples. Never combine different endpoints or pre-adjustment and verification samples. Reject samples if local UTC changes relative to Stopwatch by over one second, or sample spread exceeds two seconds. Empty/insufficient phases still fail; UDP filtering cannot be repaired by sampling.
Before every Start, Restart or Update-Restart startup, run Assets\copy.bat from Assets and check its exit status; then revalidate all EXEs and obtain a fresh token. Stop and Sync-Time do not run copy.bat. The five gameserver302-306 copies may be absent before copying if gameserver.exe exists, but must exist afterward if listed. copy.bat now stops on each copy failure and returns nonzero while preserving the original copy target list and disabled gateway copy.

process-diag-v1: stop/start logs include exact EXE paths, PIDs and sessions. After stopping, observe for five seconds and fail if an in-scope process remains or reappears. Status and post-stop/start inventories report target processes, same-name processes from other directories, unreadable paths and ServerManage. ServerManage is intentionally preserved; different deployments are reported but not terminated. This identifies leftover windows without changing the kill scope.

master-v1 update time guard: before every Start, Restart and Update-Restart (including UPDATE_SVN=false), compare Agent UTC with the Date header from a fresh HEAD request to the direct Jenkins master URL. MASTER_TIME_URL overrides JENKINS_URL. The BAT inherits JENKINS_URL when no override is specified. Use a direct controller URL such as http://10.21.0.214:8080/ so a reverse proxy does not supply its own clock. No API token or Script Console permission is required. HTTP 401/403 Date headers are accepted; redirects are not followed. Cached responses, missing/invalid Date headers, unreachable endpoints, response times over five seconds or an Agent clock jump during the check cancel the operation. The Date value has second-level precision, with approximate half-roundtrip compensation.
By default, absolute Agent/master difference >300 seconds returns exit 1 before process operations, locks, token fetches, copy.bat or SVN update; <=300 seconds proceeds. This compares both ahead/behind cases in UTC and never adjusts either clock. Standalone Check, Status, Stop and Sync-Time retain their previous behavior. Jenkins logs time-guard=master-v3-config and both UTC timestamps.

Configurable guard: PS1 parameter -MaxClockSkewMinutes (integer, default 5) and Jenkins/BAT environment parameter MAX_CLOCK_SKEW_MINUTES. A second BAT argument overrides the environment: maintain-assets.bat Update-Restart 10, or maintain-assets.bat Start -1. -1 disables the guard entirely and does not contact master or require its URL. Nonnegative values specify the minute limit (0 means zero tolerance); values below -1 are rejected. A difference exactly equal to the limit passes. This applies to Start, Restart and Update-Restart. Recommended Jenkins string parameter: MAX_CLOCK_SKEW_MINUTES, default 5. Direct PowerShell example: powershell.exe -File maintain-assets.ps1 -Action Restart -MaxClockSkewMinutes -1.
