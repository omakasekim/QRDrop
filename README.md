# QRDrop

> **맥(Mac)과 아이폰(iOS) 간에 Wi-Fi, 블루투스, 인터넷 없이 화면의 QR 코드와 카메라만으로 파일과 텍스트를 보내는 오프라인 전송기**

![Platform](https://img.shields.io/badge/Platform-macOS%20%7C%20iOS-blue)
![Swift](https://img.shields.io/badge/Swift-6.0%2B%20%2F%20SwiftUI-orange)
![Version](https://img.shields.io/badge/Version-0.5.0-informational)
![License](https://img.shields.io/badge/License-MIT-green)

---

## 핵심 기능

1. **텍스트 직접 입력 및 실시간 QR 생성**:
   - 보낼 메모나 링크를 입력하는 즉시 화면에 선명한 고해상도 QR 코드가 생성됩니다.
   - 맥/아이폰 클립보드에 복사된 내용을 클릭 한 번으로 가져오는 **[클립보드 붙여넣기]** 지원.
   - **아이폰 기본 카메라 앱**을 켜서 비추거나 QRDrop의 [받기]로 비추면 텍스트를 읽어 복사할 수 있습니다. 링크를 자동으로 열지는 않습니다.
   - 긴 텍스트는 QR 코드 한 장에 들어가는 크기(UTF-8 1,500바이트)로 나누고 **페이지 이동 버튼(`1 / 3 페이지`)** 을 보여줍니다. 텍스트 QR은 암호화되지 않습니다.

2. **파일 드래그 앤 드롭 전송**:
   - 모든 형식의 파일을 끌어다 놓으면 애니메이션 QR로 보냅니다. **받은 파일은 보낸 파일과 바이트 단위로 같습니다.** 사진도 원본 그대로 보내며, 1000픽셀 JPEG로 줄이는 옵션은 기본으로 꺼져 있습니다.
   - 약 1.3MB까지는 파운틴 코드(`QRFF`)로 보내므로 프레임을 놓치거나 중간부터 비춰도 됩니다. 더 큰 파일은 번호가 붙은 `QRF2` 프레임을 매번 다른 순서로 반복합니다. 압축한 크기로 약 42MB가 한계입니다.

3. **iOS 수신 엔진 탑재 (애니메이션 QR 광학 복원)**:
   - 받는 기기의 QRDrop에서 [받기]를 열고 화면을 비추면 프레임을 모아 파일로 조립합니다. 체크섬이 맞지 않으면 파일을 주지 않고 오류를 표시한 뒤 처음부터 다시 받습니다.
   - 두 전송이 함께 보여도 섞이지 않고 따로 모읍니다. 다른 전송을 비췄다가 돌아오면 이어서 받습니다(초기화하거나 앱을 종료하면 사라집니다).
   - `QRF1`, `QRF2`(CRC32 + SHA-256), 그리고 `QRFF` Luby Transform 파운틴 코드 스트림을 모두 수신 및 복원하며, zlib 압축 해제 및 SHA-256 무결성 검증 통과 후 iOS 파일 앱 저장 및 공유 시트(`ShareLink`)를 지원합니다.

4. **완전 오프라인 및 에어갭 보안**:
   - Wi-Fi 연결 없음, 블루투스 페어링 없음, 셀룰러 데이터 0% 사용.
   - 비행기 모드나 에어갭(Air-gapped) 보안 환경에서도 작동합니다. 파일 전송은 패스프레이즈로 암호화할 수 있습니다(`PBKDF2-HMAC-SHA256` + `AES-GCM-256`, `QRE2`). 아래 [보안](#보안-화면을-찍는-카메라가-알-수-있는-것)을 읽어보세요.

---

## 보안: 화면을 찍는 카메라가 알 수 있는 것

- **패스프레이즈가 없으면 전부입니다.** 화면을 촬영한 사람은 누구나 같은 파일을 복원할 수 있습니다. 텍스트 QR은 항상 여기에 해당합니다.
- **패스프레이즈가 있어도 파일 이름, 원본 크기, 압축 여부는 모든 프레임에 그대로 보입니다.** 내용만 암호화됩니다. 이름이 비밀이면 보내기 전에 바꾸세요. 이 값들은 AES-GCM으로 인증되지 않습니다.
- 촬영한 영상은 나중에 공격할 수 있습니다. 키 교환은 없고 키는 패스프레이즈에서만 나오므로, 짧거나 흔한 패스프레이즈는 촬영한 사람이 오프라인에서 계속 추측할 수 있습니다(1회당 PBKDF2 100만 번). 추측하기 어려운 긴 문장을 쓰고 화면이 아닌 방법으로 전달하세요. 같은 패스프레이즈로 보낸 과거 영상도 함께 풀립니다.
- 전송마다 솔트(16바이트)와 논스(12바이트)를 새로 뽑으므로 같은 키와 논스가 다시 쓰이지 않습니다.
- 체크섬(SHA-256)은 전송 오류를 찾는 것이지 보낸 사람을 증명하지 않습니다. 암호화된 전송만 패스프레이즈를 모르는 사람의 내용 변조를 막습니다.
- 받은 이름은 정리합니다: 경로, 제어 문자, 표시 순서를 바꾸는 문자를 없애고 255바이트로 자릅니다. 저장할 때 보낸 쪽의 이름으로 기존 파일을 덮어쓰지 않습니다.

## 속도 (측정값)

`qrdrop benchmark --optical`은 압축되지 않는 데이터를 실제 앱과 같은 프레임으로 만들어 QR 이미지로 그리고, 720픽셀로 줄여 흐리게 한 뒤 Vision으로 읽어 다시 조립합니다. **화면과 카메라는 쓰지 않으므로 실제 기기의 속도가 아니라 상한에 가까운 값입니다.** 아래는 30 FPS로 환산한 값입니다.

| 데이터 | 놓친 프레임 | 최소 프레임 | 보여준 프레임 | 시간 | 속도 |
|---|---|---|---|---|---|
| 20,000 B | 10% | 45 | 51 | 1.7초 | 11.5 KiB/s |
| 100,000 B | 10% | 223 | 254 | 8.5초 | 11.5 KiB/s |
| 1,000,000 B | 10% | 1,539 | 1,753 | 58.4초 | 16.7 KiB/s |
| 1,000,000 B | 25% | 1,539 | 2,151 | 71.7초 | 13.6 KiB/s |
| 1,500,000 B (`QRF2` 반복) | 10% | 2,308 | 6,676 | 222.5초 | 6.6 KiB/s |

약 1.3MB를 넘으면 파운틴 코드를 쓸 수 없어, 놓친 프레임을 다음 반복까지 기다려야 하므로 훨씬 느립니다.

실제로는 카메라가 초당 읽는 프레임 수, 거리, 초점, 화면 반사에 따라 느려집니다. 진행이 느리면 FPS를 낮추세요.

## 권한과 화면

- 카메라 권한은 [받기]에만 필요합니다. 거부하면 이유와 [설정 열기] 버튼을 보여주며, 보내기는 계속 쓸 수 있습니다.
- 파일을 재생하는 동안과 [받기] 화면에서는 화면이 꺼지지 않습니다. 아이폰은 재생 중에 밝기를 최대로 올리고, 멈추거나 앱을 벗어나면 원래대로 돌립니다. 앱이 강제로 종료되면 밝기는 돌아오지 않을 수 있습니다.

## 이전 버전과의 호환

- 받기: v0.1의 `QRF1`, v0.2 이후의 `QRF2`와 `QRFF`, `QRE1`과 `QRE2` 암호화를 모두 읽습니다.
- 보내기: 앱이 이제 `QRF1` 대신 `QRFF`/`QRF2`를 보여주므로 받는 쪽은 v0.2.0 이상이어야 하고, 암호화했다면 v0.4.0 이상이어야 합니다. v0.1 수신기에는 `qrdrop encode --v1`의 프레임만 통합니다.

---

## v0.4.1 수신 측 백그라운드 복호화

- 전송이 끝나면 PBKDF2 키 유도(약 0.2초), 체크섬 검증, 압축 해제를 메인 스레드가 아닌 백그라운드 작업에서 실행하고 결과만 메인 액터에서 반영합니다. 그동안 상태 표시줄에 스피너와 "복호화 중…"이 보입니다.
- 수신기를 초기화하거나, 새 전송이 시작되거나, 수신 화면을 벗어나면 작업을 취소하고 결과를 버립니다. 화면으로 돌아오면 모든 청크가 있을 때 다시 시작합니다.
- 재구성이 끝난 뒤 계속 들어오는 파운틴 드롭릿이 복호화를 반복 실행하던 문제를 고쳤습니다.

## v0.4.0 패스프레이즈 KDF 강화 (형식 변경)

- **느린 패스프레이즈 KDF**: v0.3.0까지 암호화 봉투(`QRE1`)는 패스프레이즈에 `HKDF-SHA256`만 적용해, 약한 패스프레이즈를 빠르게 무차별 대입할 수 있었습니다. 새 전송은 항상 `QRE2` 봉투를 쓰며, CommonCrypto `CCKeyDerivationPBKDF`의 `PBKDF2-HMAC-SHA256`(기본 1,000,000회 반복, 전송마다 16바이트 랜덤 솔트)으로 키를 늘린 뒤 컨텍스트 분리를 위해 `HKDF-SHA256`을 한 번 더 적용합니다. Apple M4에서 키 유도 1회에 약 156-176 ms가 걸립니다. 서드파티 암호 라이브러리는 쓰지 않습니다(Apple 프레임워크에는 scrypt나 Argon2id가 없습니다).
- **헤더 형식**: 문자열 `QRE2|p1|<반복 횟수>|<솔트>|<논스>|<태그>|<암호문>`, 바이너리 `[4B "QRE2"][1B KDF ID 0x01][4B 반복 횟수, 빅엔디언][16B 솔트][12B 논스][16B 태그][암호문]`. KDF ID, 반복 횟수, 솔트, 논스는 모두 AES-GCM AAD에 묶여 있어 헤더를 조작하면 인증에 실패합니다.
- **매개변수 상한**: 수신 측은 반복 횟수가 100,000-4,000,000 범위일 때만 받아들이고, 범위를 벗어나면 키 유도를 하기 전에 `kdfParametersOutOfBounds`로 거부합니다. 모르는 KDF ID는 `unsupportedKDF`로 거부합니다.
- **하위 호환**: v0.2-v0.3이 만든 `QRE1` 봉투와 암호화 전송(`QRF2`/`QRFF`)은 계속 복호화됩니다. 새 전송은 `QRE1`을 만들지 않습니다. v0.3.0 이하 수신기는 `QRE2` 전송을 열 수 없으므로 송수신 양쪽을 0.4.0으로 업데이트하세요.

## v0.3.0 보안 수정

- **압축 폭탄 방어**: `DataCompressor.decompressBounded`가 이전에는 전체 zlib 스트림을 메모리에 먼저 풀고 나서 크기를 검사했습니다. 이제 `Compression` 프레임워크 스트리밍으로 해제하며, 출력이 선언된 원본 크기를 넘는 순간 중단합니다. 1 MiB로 선언되었지만 256 MiB로 풀리는 페이로드를 해제할 때 늘어나는 메모리 최대치가 수백 MiB에서 64 MiB 미만으로 줄었습니다(회귀 테스트 `DecompressionBombTests`).
- **CI**: macOS에서 Swift 패키지를 빌드하고 `swift test`를 실행합니다.

## v0.2.0 주요 업그레이드 및 CLI 사용법

`v0.2.0`부터 `QRDrop`은 Xcode 유니버설 앱(`QRDrop.xcodeproj`)과 함께 Swift Package Manager 라이브러리(`QRDropCore`) 및 커맨드라인 도구(`qrdrop`)를 제공합니다.

### 1. 프로토콜 v2 (`QRF2`) 및 Luby Transform 파운틴 코딩 (`QRFF`)
- **`QRF2` 프레임**: 프레임별 IEEE 802.3 `CRC32` 체크섬, `PacketFlags` 비트마스크, 전체 64자리 `SHA-256` 해시, 경로 탐색(`../`) 및 제어 문자 파일명 살균(`TransferPacket.sanitizeFileName`), 크기 상한 검증 압축 해제(`DataCompressor.decompressBounded`)를 지원합니다.
- **`QRFF` 파운틴 코드**: 결정론적 `SplitMix64` 차수 샘플링과 GF(2) 가우스-조르단 소거법 디코더(`FountainDecoder`)를 통해 프레임 유실이나 순서 뒤바뀜이 발생해도 선형 독립인 드롭릿을 블록 수만큼 모으면 원본을 복원합니다. 블록은 최대 2,048개이며, 넘으면 인코더가 거부합니다.

```bash
# 빌드 및 전체 테스트 스위트 실행
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test

# 버전 확인
.build/debug/qrdrop --version

# 파운틴 코딩(QRFF) + AES-GCM-256 암호화 인코딩 및 파이프라인 복원
.build/debug/qrdrop encode --text "Air-gapped optical fountain payload test" --name "secret.txt" --fountain --passphrase "k1" \
  | .build/debug/qrdrop decode --passphrase "k1" --json
```

### 2. AES-GCM-256 암호화 페이로드 봉투 (`QRE2`, 기존 `QRE1` 복호화 지원)
- v0.4.0부터 패스프레이즈와 16바이트 랜덤 솔트로 `PBKDF2-HMAC-SHA256`(기본 1,000,000회) 키를 유도하고, 도메인 분리 컨텍스트(`QRDrop-v0.4-PBKDF2-AES256GCM`)로 `HKDF<SHA256>`을 적용한 뒤, 헤더(KDF 매개변수 포함)와 컨텍스트를 AAD(Associated Authenticated Data)로 바인딩하여 `AES.GCM`으로 암호화합니다. v0.2-v0.3의 `QRE1`(HKDF 전용) 봉투는 복호화만 지원합니다.

```bash
# 단독 QRE2 암호화 봉투 생성 (--json 출력 지원)
.build/debug/qrdrop encrypt --text "Classified optical memo" --passphrase "vault-key" --context "ops" --json
```

### 3. 구조화된 QR 페이로드 인코더 및 검증기 (`Wi-Fi`, `vCard 3.0`, `URI`, `Inspector`)
- 특수문자 이스케이프 및 길이·제어문자 검증이 포함된 `WIFI:` 네트워크 설정, `BEGIN:VCARD` 연락처, 위험 스킴(`javascript:`, `data:`, `file:`, `vbscript:`)을 차단하는 `URIPayload`, 그리고 모든 QR 문자열 포맷을 자동 분류하는 `QRPayloadInspector`를 제공합니다.

```bash
# Wi-Fi QR 페이로드 생성
.build/debug/qrdrop payload wifi --ssid "AirGap_Lab" --password "optical-transfer" --auth WPA --json

# vCard 3.0 연락처 QR 페이로드 생성
.build/debug/qrdrop payload vcard --name "Jeong Hoon Kim" --org "QRDrop" --email "contact@example.com" --json

# 받은 프레임을 폴더에 저장 (보낸 쪽의 이름 사용, 기존 파일은 덮어쓰지 않음)
.build/debug/qrdrop decode --input frames.txt --output-dir ~/Downloads

# QR 이미지를 그리고 다시 읽는 전체 경로 측정
.build/release/qrdrop benchmark --optical --bytes 100000 --loss 0.1

# 파운틴 코딩 손실 복원 벤치마크 (25% 프레임 손실 시뮬레이션)
.build/debug/qrdrop benchmark --bytes 8192 --chunk-size 256 --loss 0.25 --json
```

---

## 아이폰(iOS)에 설치 및 사용하는 방법

### 방법 1: Xcode로 내 아이폰에 직접 설치 (가장 추천)
1. Mac에 아이폰을 케이블로 연결합니다.
2. Mac에서 `QRDrop.xcodeproj`를 더블 클릭하여 Xcode로 엽니다.
3. 상단 기기 선택 창에서 `My Mac` 대신 **연결된 본인의 아이폰**을 선택합니다.
4. 좌측 프로젝트 설정(`QRDrop`) -> **Signing & Capabilities** 탭에서 **Team**을 본인의 개인 Apple ID(무료 개발자 계정)로 선택합니다.
5. `Cmd + R`을 누르면 아이폰에 **QRDrop** 앱이 자동으로 설치되고 실행됩니다.
   *(처음 실행 시 아이폰 [설정] -> [일반] -> [VPN 및 기기 관리]에서 개발자 신뢰를 탭해주시면 됩니다)*

### 방법 2: SideStore / AltStore / Sideloadly를 이용한 설치 (.ipa)
1. Xcode에서 직접 빌드해 IPA로 내보냅니다(저장소에는 IPA가 들어 있지 않습니다).
2. Sideloadly 또는 AltStore로 해당 IPA를 아이폰에 설치합니다.

---

## 사용 시나리오

* **시나리오 A: 별도 앱 설치 없이 아이폰 순정 카메라로 텍스트 받기**
  1. 맥에서 `QRDrop` 실행 -> [텍스트 직접 입력]에 메모나 링크 입력
  2. 아이폰 기본 카메라를 켜고 맥 화면의 QR 코드를 비춤
  3. 노란색 안내 박스를 탭하여 복사 또는 사파리 이동

* **시나리오 B: iOS QRDrop 앱으로 파일 받기**
  1. 맥에서 `QRDrop` 실행 -> [파일 드롭 전송]에 문서 파일 드롭 (고속 애니메이션 QR 재생 시작)
  2. 아이폰에서 `QRDrop` 실행 -> 상단 [받기 (카메라 스캔)] 탭 선택
  3. 맥 화면을 비추고 완료가 표시될 때까지 기다림. 암호화된 전송이면 패스프레이즈 입력
  4. [파일로 저장] 또는 [공유]를 눌러 메모, 파일 앱 등에 저장

---

## 기술 스택

- **UI Framework**: SwiftUI (Universal macOS & iOS, ViewThatFits 반응형 레이아웃)
- **Vision & Camera**: AVFoundation (`AVCaptureSession`, `AVCaptureMetadataOutput`), Vision Framework
- **Integrity, Erasure Coding & Cryptography**: Apple CryptoKit (`SHA-256`, `HKDF<SHA256>`, `AES.GCM`), CommonCrypto (`PBKDF2-HMAC-SHA256`), IEEE 802.3 `CRC32`, GF(2) Luby Transform Fountain Code, Compression Framework (`zlib`)
- **Architecture**: Strict Concurrency (Swift 6 Ready), SwiftPM (`QRDropCore` + `qrdrop` CLI + `QRDropTests`), Zero-Warning Build
