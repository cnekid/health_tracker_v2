# HealthTracker

스마트 체중계(BLE) 실시간 수신용 **macOS 독립 앱(`HealthTracker.app`)**과 혈압(카메라 OCR·수기 입력)·지표 조회·Apple 건강 단축어 연동을 담당하는 **iOS Safari PWA(`index.html`)**를 Firebase Firestore로 동기화하는 개인 건강 관리 프로젝트입니다.

## 아키텍처 개요

- **macOS 독립 앱 (`mac/` ➔ `/Applications/HealthTracker.app`)**
  - Swift 5(`AppKit`, `WKWebView`, `CoreBluetooth`, `NWListener`) 기반 단일 독립 창 앱
  - 동적 로컬 포트(`port: 0`) 바인딩으로 타 서비스와 포트 충돌 방지
  - 스마트 체중계 BLE 신호 수신 및 14대 BIA 체성분 산출 후 Firestore(`scale_records`) 저장
- **iOS Safari PWA (`index.html`, GitHub Pages)**
  - iOS Safari 홈 화면 추가(PWA) 지원 (`apple-touch-icon.png`)
  - 혈압계 LCD 카메라 OCR / 수기 입력, 체중·혈압 추이 그래프 및 상세 지표 매트릭스 제공
  - Firestore(`scale_records`, `bp_records`) 양방향 동기화 및 Apple 건강 단축어(`shortcuts://`) 연동

## 폴더 구조

```text
.
├── index.html                  # iOS Safari PWA 메인 앱 (GitHub Pages 서빙)
├── apple-touch-icon.png        # iOS 홈 화면 아이콘 (180x180)
├── firebase_config.example.js  # Firebase 설정 템플릿
└── mac/
    ├── build.sh                # Universal Binary 빌드 및 /Applications/HealthTracker.app 설치
    ├── Sources/                # AppMain.swift, BleRadar.swift, LocalServer.swift
    └── Resources/              # monitor.html, Info.plist, AppIcon.icns
```

## 로컬 세팅 및 macOS 앱 빌드

1. 루트 디렉토리에 `firebase_config.js`를 생성합니다 (`.gitignore`로 Git 업로드 제외됨):

```bash
cp firebase_config.example.js firebase_config.js
```

2. `firebase_config.js`에 본인 Firebase 프로젝트의 웹 앱 설정을 입력합니다.
3. macOS 앱을 빌드하고 `/Applications/HealthTracker.app`에 설치합니다:

```bash
./mac/build.sh
```

## iOS Safari PWA 연동

1. GitHub Pages(`https://cnekid.github.io/health_tracker_v2/`) 또는 맥북 앱 내 **`아이폰 연동 QR`**을 통해 Safari로 접속합니다.
2. Safari 하단 **`공유` → `홈 화면에 추가`**로 설치하면 풀스크린 웹 앱으로 동작하며, 최초 실행 시 Firestore의 기존 기록을 자동으로 전체 동기화합니다.
