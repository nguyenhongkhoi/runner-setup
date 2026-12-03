# runner-setup

Biến một máy Windows có GPU thành **máy chạy** để máy code điều khiển qua SSH, đi qua Radmin VPN.
Bộ cài tự gia cố và **tự hồi phục**: SSH và Radmin bị tắt, bị xóa, thậm chí bị gỡ hẳn thì sau khoảng 3 phút sẽ tự quay lại.

Repo công khai, nên bên trong không có IP, tên user hay danh sách máy. IP của máy code được truyền vào bằng tham số `-CodeIP`.
`code_machine_key.pub` là **public key**, công khai được. Private key chỉ nằm trên máy code.

## Cài máy mới (khoảng 10 phút, qua AnyDesk)

1. **Cài Radmin VPN** từ https://www.radmin-vpn.com/. Mở lên, bấm **Power On**, vào **Network → Join Network** và nhập đúng tên network cùng mật khẩu. Kiểm tra máy code hiện chấm xanh.
2. **Mở PowerShell bằng Run as administrator** rồi dán khối sau. Thay `<IP>` bằng IP Radmin của máy code; AI sẽ đưa sẵn lệnh có IP đúng.
   ```powershell
   $z = "$env:TEMP\rs.zip"; Invoke-WebRequest https://github.com/nguyenhongkhoi/runner-setup/archive/refs/heads/main.zip -OutFile $z
   Expand-Archive $z "$env:TEMP\rs" -Force
   powershell -ExecutionPolicy Bypass -File "$env:TEMP\rs\runner-setup-main\setup_runner.ps1" -CodeIP <IP>
   ```
   Không cần cài git. Lần đầu cài OpenSSH Server có thể mất vài phút. Muốn tự chọn ổ thì thêm `-WorkDir E:\workspaceq`. Mặc định shell SSH là `cmd` (login nhanh, không dính profile conda); muốn dùng PowerShell làm shell mặc định thì thêm `-LoginShell powershell`.
3. Gửi cho AI khối **`=== SUMMARY ===`** ở cuối màn hình, kèm khối `=== CHECK ===` nếu có dòng FAIL.
4. **Đợi AI báo đã SSH vào được bằng key**, rồi chạy lại với `-PasswordOff` (từ đó chỉ còn vào được bằng key):
   ```powershell
   powershell -ExecutionPolicy Bypass -File "$env:TEMP\rs\runner-setup-main\setup_runner.ps1" -PasswordOff
   ```
   Không làm bước này trước khi key chạy được, nếu không có thể tự khóa mình ở ngoài.

Thiếu Python, Git hoặc driver NVIDIA thì tự cài; script không cài phần mềm hệ thống.
Chỉ kiểm tra, không sửa gì: chạy với `-Check`. Chạy lại bao nhiêu lần cũng an toàn.

## Script làm gì

| Bước | Nội dung |
|---|---|
| a | Tạo thư mục làm việc `<ổ>:\workspaceq` (ổ không phải C, còn trống nhiều nhất) |
| b | OpenSSH Server: Automatic, tự restart khi lỗi, **shell mặc định là cmd (`/c`)** — tránh login nạp profile chậm/lỗi (vd Anaconda in ParserError mỗi lần SSH). Thêm `-LoginShell powershell` nếu muốn dùng PowerShell |
| c | Public key của máy code vào `administrators_authorized_keys`, đặt đúng quyền |
| d | Tường lửa `sshd-radmin`: cổng 22 chỉ nhận từ IP máy code. `runner-isolate-in`: chặn mọi kết nối vào từ dải Radmin `26.0.0.0/8`, trừ máy code |
| e | Radmin: Automatic, tự restart, backup file, cấm user thường xóa. Lưu **gói MSI** và **bản sao registry** (danh tính, IP, network) để cài lại im lặng |
| f | **Watchdog**: 2 tác vụ SYSTEM (chạy lúc khởi động và mỗi 3 phút, lệch 90 giây, canh chéo nhau) **+ lớp 3 là một WMI permanent event subscription** tên `RunnerGuard` (chạy watchdog mỗi ~3 phút, độc lập Task Scheduler, lưu trong WMI repository nên sống qua khởi động lại). Cả 3 lớp dựng lại lẫn nhau khi thiếu |
| g | Không ngủ, không hibernate khi cắm điện |
| i | **Ẩn Radmin**: không tự mở giao diện, tắt icon khay. VPN vẫn chạy nhờ dịch vụ |
| h | (`-PasswordOff`) chỉ cho vào bằng key |
| j | Lưu `sshd_config` gốc, tạo **bản sao ẩn** `C:\ProgramData\RunnerGuard` của mọi backup |

### Watchdog tự sửa những gì (đã thử phá thật)

| Bị phá | Tự sửa |
|---|---|
| Tắt Radmin/sshd, hoặc đặt Disabled | Bật lại, đưa về Automatic |
| Xóa service Radmin/sshd, gỡ OpenSSH | Chép lại từ backup, tạo lại service |
| **Gỡ hẳn Radmin bằng uninstaller** | Cài lại im lặng từ MSI và nạp registry gốc; máy quay lại **đúng IP, đúng network** (đo được khoảng 40 giây) |
| Xóa, tắt hoặc sửa luật tường lửa | Tạo lại đúng như cũ |
| Xóa key của máy code | Thêm lại |
| Sửa `sshd_config` | Chép lại bản gốc, restart sshd |
| Xóa 1 hoặc **cả 2** tác vụ watchdog | Tác vụ còn lại, hoặc WMI (lớp 3), đăng ký lại từ XML |
| Xóa WMI subscription `RunnerGuard` | Hai tác vụ tạo lại filter/consumer/binding |
| Xóa thư mục backup trong `workspaceq` | Chép lại từ bản sao ẩn, và ngược lại |

**Không tự sửa được:** cài lại Windows; một admin cố ý xóa **cùng lúc đủ 3 lớp** (2 tác vụ + WMI subscription `RunnerGuard`), hoặc xóa đủ mọi bản sao script (`workspaceq\_watchdog` + `C:\ProgramData\RunnerGuard`); bị kick hoặc ban khỏi network Radmin, hoặc network đổi mật khẩu; máy bị tắt hẳn (muốn tự bật lại khi có điện: BIOS → Restore on AC Power Loss = Power On).

## Máy code đổi IP Radmin

Trên **từng** máy chạy (AnyDesk, PowerShell admin):
```powershell
powershell -ExecutionPolicy Bypass -File "<thư mục repo>\doi_ip_may_code.ps1" -NewIP 26.x.x.x
```
Script sửa cả 2 luật tường lửa **và IP trong watchdog**. Nếu không sửa IP trong watchdog, watchdog sẽ đổi ngược lại.

## Chép file lớn giữa hai máy chạy (máy nhận mạng yếu)

Dùng khi một máy chạy không tải nổi gói (vd torch CUDA ~3,4 GB) còn máy chạy khác mạng tốt. Dữ liệu đi thẳng giữa hai máy chạy qua Radmin, không qua máy code.

1. Máy gửi tải wheel cho bản Python của máy nhận (chỉ tải, không cài):
   `wheels_download.ps1 -Python <venv>\Scripts\python.exe -Work <workspaceq> -Out <workspaceq>\_setup\peer\wheels -PyVer 3.11 -Torch 2.8.0 -Cuda cu128`
2. Máy nhận mở ngoại lệ **tạm thời** cho đúng một IP máy gửi, một cổng:
   `peer_allow.ps1 -PeerIP 26.x.x.x -Port 18765 -ExpireHours 24`. Script bỏ IP đó ra khỏi `runner-isolate-in`, thêm luật `runner-peer-in` (TCP cổng đó, chỉ từ IP đó), sửa luôn dải IP trong watchdog để watchdog không đổi ngược, và tạo tác vụ SYSTEM `RunnerPeerExpire` tự đóng khi hết giờ. Máy code luôn được giữ ngoài dải chặn.
3. Máy nhận chạy `python -I peer_xfer.py serve --bind <IP Radmin của nó> --port 18765 --dir <thư mục nhận> --token <chuỗi bí mật>`; máy gửi chạy `python -I peer_xfer.py send --host <IP máy nhận> --port 18765 --dir <thư mục wheel> --token <chuỗi đó> --quit`. Gửi theo khúc 8 MB, đứt thì gửi tiếp từ chỗ dừng, kiểm sha256 từng file. Chỉ dùng thư viện chuẩn của Python.
4. Máy nhận cài offline vào venv trong workspaceq rồi thử import + một phép nhân ma trận trên GPU:
   `wheels_install.ps1 -Work <workspaceq> -Venv <workspaceq>\<venv> -Wheels <thư mục nhận> -BasePython <python gốc> -Packages "torch==2.8.0+cu128,numpy,..."`
5. Đóng ngoại lệ: `peer_allow.ps1 -Remove`, sau đó xóa thư mục wheel ở cả hai máy.

Trong lúc ngoại lệ đang mở, `setup_runner.ps1 -Check` sẽ báo FAIL ở dòng `runner-isolate-in`. Đó là điều mong đợi; sau `-Remove` dòng đó PASS lại.

## Gỡ bộ cài khỏi một máy

Phải gỡ cả 3 lớp watchdog trước, nếu không chúng dựng lại mọi thứ. Chạy PowerShell admin:
```powershell
Unregister-ScheduledTask -TaskName RunnerWatchdog -Confirm:$false
Unregister-ScheduledTask -TaskName RunnerWatchdogB -Confirm:$false
Get-WmiObject -Namespace root\subscription -Class __FilterToConsumerBinding | Where-Object { $_.Filter -like '*RunnerGuard*' } | Remove-WmiObject
Get-WmiObject -Namespace root\subscription -Class CommandLineEventConsumer -Filter "Name='RunnerGuard'" | Remove-WmiObject
Get-WmiObject -Namespace root\subscription -Class __EventFilter -Filter "Name='RunnerGuard'" | Remove-WmiObject
Remove-Item -Recurse -Force C:\ProgramData\RunnerGuard
```
Sau đó tùy ý xóa các luật `sshd-radmin`, `runner-isolate-in` và dòng key trong `C:\ProgramData\ssh\administrators_authorized_keys`.
