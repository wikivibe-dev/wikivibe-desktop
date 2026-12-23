// Node's Windows mode bits cannot express or verify a DACL. Use the inbox
// .NET Framework ACL APIs in one non-interactive process per setup operation.
// This fixed program only sees operation names and UTF-16 paths, never content.
import { spawn } from 'node:child_process';
import path from 'node:path';
import { createInterface } from 'node:readline';

const program = String.raw`
$ErrorActionPreference = 'Stop'
$me = [Security.Principal.WindowsIdentity]::GetCurrent().User
$trusted = @($me.Value, 'S-1-5-18', 'S-1-5-32-544') # user, SYSTEM, Administrators
# The Windows volume root can be owned by TrustedInstaller.
$systemOwners = $trusted + 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'
$readOnly = [int][Security.AccessControl.FileSystemRights]::ReadAndExecute -bor [int][Security.AccessControl.FileSystemRights]::Synchronize
$privateFile = [Security.AccessControl.FileSecurity]::new()
$privateDir = [Security.AccessControl.DirectorySecurity]::new()
$privateFile.SetSecurityDescriptorSddlForm("O:$($me.Value)D:P(A;;FA;;;$($me.Value))", 'Owner, Access')
$privateDir.SetSecurityDescriptorSddlForm("O:$($me.Value)D:P(A;OICI;FA;;;$($me.Value))", 'Owner, Access')
$hash = [Security.Cryptography.SHA256]::Create()
function Check-Access($security, $ancestor = $false) {
  $descriptor = [Security.AccessControl.RawSecurityDescriptor]::new($security.GetSecurityDescriptorBinaryForm(), 0)
  $acl = $descriptor.DiscretionaryAcl
  $principals = if ($ancestor) { $systemOwners } else { $trusted }
  if ($descriptor.Owner.Value -notin $principals -or $null -eq $acl) { throw 'owner' }
  # Above the profile, creating a sibling does not allow replacing the profile.
  $allowed = $readOnly
  if ($ancestor) { $allowed = $allowed -bor [int][Security.AccessControl.FileSystemRights]::WriteData -bor [int][Security.AccessControl.FileSystemRights]::AppendData }
  foreach ($ace in $acl) {
    # PowerShell 5.1 cannot cast every combined ACE flag value back to its enum.
    if ($ace.AceType -eq 'AccessDenied' -or ([int]$ace.AceFlags -band [int][Security.AccessControl.AceFlags]::InheritOnly)) { continue }
    if ($ace.AceType -ne 'AccessAllowed' -or
        ($ace.SecurityIdentifier.Value -notin $principals -and ($ace.AccessMask -band (-bnot $allowed)))) { throw 'writable' }
  }
  return $descriptor
}
while ($null -ne ($line = [Console]::ReadLine())) {
  $created = $false
  try {
    $op, $encoded = $line.Split(' ')
    $p = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($encoded))
    $directory = $op -in 'home','directory','mkdir'
    if ($op -eq 'home') {
      $volume = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($p))
      if ($volume.DriveType -ne 'Fixed' -or $volume.DriveFormat -notin 'NTFS','ReFS') { throw 'volume' }
      $parents = [Collections.Stack]::new()
      for ($dir = [IO.DirectoryInfo]::new($p).Parent; $null -ne $dir; $dir = $dir.Parent) { $parents.Push($dir) }
      foreach ($dir in $parents) {
        if ([int]$dir.Attributes -band [int][IO.FileAttributes]::ReparsePoint) { throw 'reparse' }
        [void](Check-Access ($dir.GetAccessControl()) $true)
      }
    } elseif ($op -eq 'mkdir') {
      [void][IO.Directory]::CreateDirectory($p, $privateDir)
    } elseif ($op -eq 'create') {
      # Supply SECURITY_ATTRIBUTES at creation. Tightening a writable empty
      # file later would not revoke read handles opened in the meantime.
      [IO.FileStream]::new($p, [IO.FileMode]::CreateNew, [Security.AccessControl.FileSystemRights]::FullControl,
        [IO.FileShare]::None, 4096, [IO.FileOptions]::None, $privateFile).Dispose()
      $created = $true
    } elseif ($op -notin 'directory','file') { throw 'operation' }
    $attributes = [int][IO.File]::GetAttributes($p)
    if (($attributes -band [int][IO.FileAttributes]::ReparsePoint) -or
        [bool]($attributes -band [int][IO.FileAttributes]::Directory) -ne $directory) { throw 'type' }
    $security = if ($directory) { [IO.Directory]::GetAccessControl($p) } else { [IO.File]::GetAccessControl($p) }
    $descriptor = Check-Access $security
    $acl = $descriptor.DiscretionaryAcl
    $flags = if ($directory) { 3 } else { 0 } # OBJECT_INHERIT | CONTAINER_INHERIT
    $private = $security.AreAccessRulesProtected -and $descriptor.Owner -eq $me -and $acl.Count -eq 1 -and
      $acl[0].AceType -eq 'AccessAllowed' -and [int]$acl[0].AceFlags -eq $flags -and
      $acl[0].SecurityIdentifier -eq $me -and $acl[0].AccessMask -eq [int][Security.AccessControl.FileSystemRights]::FullControl
    if ($op -in 'mkdir','create' -and !$private) { throw 'protection' }
    [Console]::WriteLine(([int]$private).ToString() + ' ' + [Convert]::ToBase64String($hash.ComputeHash($security.GetSecurityDescriptorBinaryForm())))
  } catch {
    if ($created) { [IO.File]::Delete($p) }
    [Console]::WriteLine('unsafe')
  }
}
`;
const encoded = Buffer.from(program, 'utf16le').toString('base64');
const unsafe = () => new Error('Небезопасный путь или недоступна проверка прав Windows.');

export async function withWindowsACL(operation) {
  const system = process.env.SystemRoot;
  if (!system || !/^[a-z]:\\/i.test(system)) throw unsafe();
  const executable = path.join(system, 'System32/WindowsPowerShell/v1.0/powershell.exe');
  const child = spawn(executable, ['-NoLogo', '-NoProfile', '-NonInteractive', '-EncodedCommand', encoded], {
    cwd: path.dirname(executable), env: { SystemRoot: system, windir: system },
    windowsHide: true, stdio: ['pipe', 'pipe', 'ignore']
  });
  const stopped = new Promise(resolve => {
    child.once('error', () => resolve(false));
    child.once('close', code => resolve(code === 0));
  });
  if (!child.pid) { await stopped; throw unsafe(); }
  const responses = createInterface({ input: child.stdout, crlfDelay: Infinity });
  const lines = responses[Symbol.asyncIterator]();
  child.stdin.on('error', () => child.kill());
  const check = async (command, target) => {
    if (!child.stdin.writable || !/^[a-z]:\\/i.test(target)) throw unsafe();
    const timeout = setTimeout(() => child.kill(), 5000);
    try {
      child.stdin.write(`${command} ${Buffer.from(target, 'utf16le').toString('base64')}\n`);
      const { value } = await lines.next();
      if (!/^[01] [a-zA-Z0-9+/]{43}=$/.test(value)) throw unsafe();
      return { private: value[0] === '1', stamp: value.slice(2) };
    } finally { clearTimeout(timeout); }
  };
  try { return await operation(check); }
  finally {
    child.stdin.end();
    if (!await stopped) throw unsafe();
  }
}
