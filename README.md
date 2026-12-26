<p align="center">
  <img src="Resources/AppIcon.png" width="144" height="144" alt="BlueRay Player Icon" />
</p>

<h1 align="center">BlueRay Player for macOS</h1>

<p align="center">
  macOS / Apple Silicon 네이티브 블루레이 플레이어 · 원본 HDMV 메뉴 · Whisper 음성 자막 · AI 문맥 번역
</p>

> **🤖 AI 작성 명시 / AI-Generated Project Notice**  
> 이 프로젝트의 전체 소스 코드, 아키텍처, 테스트, 아이콘 디자인 및 문서는 **AI(Google Antigravity / Gemini)**에 의해 작성되었습니다.  
> *This project's source code, architecture, tests, app icon, and documentation were authored by AI (Google Antigravity / Gemini).*

---

## 주요 기능

- **순수 macOS 네이티브 블루레이 & 동영상 재생 엔진**
  - 물리 블루레이 광학 드라이브(`/Volumes/*`), `BDMV` 폴더, `.iso` 이미지(마운트 없이 직접 재생), 일반 동영상(`MKV`, `M2TS`, `MP4`, `MOV`, `TS`) 지원
  - **블루레이 원본 HDMV 인터랙티브 메뉴** 지원 (탑 메뉴 · 팝업 메뉴 · IG 오버레이 · 마우스/방향키 조작) + 타이틀·에피소드·챕터·오디오 직접 선택
  - **Apple VideoToolbox** 하드웨어 가속 디코딩(H.264 / HEVC 4K / MPEG-2) + 소프트웨어 자동 폴백
  - 비동기 더블 버퍼(4MB×2) 광학 드라이브 프리페치 및 Dolby TrueHD 40-샘플 패킷 병합(Coalescing)으로 끊김 없는 1.0x 무손실 오디오·영상 동기화
  - `AVSampleBufferDisplayLayer` + `AVAudioEngine` 기반 네이티브 렌더링 및 0.5x~2.0x 배속(음정 보정)

- **스마트 한국어 자막 파이프라인**
  1. **자동 우선순위 선택**: 내장 한글 자막 → 영구 저장된 번역 캐시(`.ko.srt`) → 동일 폴더 외부 자막(`.srt`, `.ass`, `.vtt`, `.smi` EUC-KR 자동 인식)
  2. **인터넷 자막 검색 (OpenSubtitles.com API)**: 파일 해시(`OSDbHash`) 및 블루레이 제목 기반 한글 자막 검색·적용
  3. **원본 음성 기반 한국어 자막 생성 (`whisper-cli` Apple Silicon GPU)**:
     - 선택한 오디오 트랙(예: 일본어 음성)을 16kHz WAV로 1회 추출·캐시 → 로컬 Metal GPU `whisper-cli` 음성 인식(`-mc 0 -sns -nth 0.65` 환각 방지) → **WAV 파형 에너지(RMS) 기반 음성 시작점 정밀 싱크 정렬** → 영문 중역 없이 `일→한` / `영→한` 직번역 후 영구 저장
  4. **블루레이 PGS 이미지 자막 자동 OCR (Apple Vision)**: 이미지 기반 영문 PGS 자막 고속 인식 및 실시간/사전 일괄 번역(실시간 번역 결과도 자동 누적 캐시 저장)
  5. **자연스러운 문맥 번역 엔진 + 최신 모델 자동 업데이트**
     - **Gemini API**: `x-goog-api-key` 헤더 인증(`AQ.` 키 완벽 지원), 일본어 평어/경어 구분 및 동음이의어 오인식 문맥 보정, **앱 실행 시 최신 LLM 모델 목록 자동 조회·업데이트**
     - **OpenAI / 호환 LLM API** (Ollama, LM Studio 로컬 LLM 포함)
     - **Apple 온디바이스 번역** (macOS 15+ 내장, API 키 불필요·무료·오프라인)

- **시청 편의 기능**
  - **이어보기(자동 위치 저장 & 제안)**: 타이틀·파일별 마지막 시청 위치를 자동 저장하고, 다시 열 때 상단 배너 및 홈 화면에서 `이어보기` 제안
  - **하단 조정창 자동 회피**: 재생 컨트롤 바가 표시되면 자막이 컨트롤 바 위로 부드럽게 올라가 가려지지 않음
  - **한글만 표시 / 한영 동시 표시**, 실시간 싱크 보정(`±0.1s`, `±0.5s`, `±1.0s`), 번역 완료된 `.srt` 내보내기

---

## 시스템 요구 사항 및 빌드

### 요구 사항
- macOS 15.0+ (Apple Silicon 권장), Xcode / Swift 6+
- Homebrew 패키지:

```bash
brew install libbluray libaacs ffmpeg whisper-cpp
```

### 앱 번들(`.app`) 및 DMG 패키징 빌드

```bash
chmod +x scripts/build_app.sh scripts/build_dmg.sh
./scripts/build_app.sh
open BlueRayPlayer.app

# 배포용 .dmg 생성 (dist/BlueRayPlayer-0.0.1-macOS-arm64.dmg)
APP_VERSION=0.0.1 ./scripts/build_dmg.sh
```

개발 모드 실행:

```bash
swift run BlueRayPlayer
```

단위 테스트 실행:

```bash
swift test
```

---

## 상용 블루레이 AACS 복호화 (선택)

암호화되지 않은 BDMV/MKV/M2TS 파일은 별도 설정 없이 바로 재생됩니다.  
시판 AACS 암호화 블루레이 디스크를 재생하려면 사용자가 직접 `KEYDB.cfg` 파일을 아래 경로에 배치해야 합니다 (본 저장소에는 어떠한 키 파일도 포함되지 않습니다):

```text
~/.config/aacs/KEYDB.cfg
```

---

## 환경설정 (`⌘,`)

- **번역 엔진**: Gemini API 키(`AQ....`), OpenAI/로컬 LLM, 또는 Apple 온디바이스 번역 선택  
  *(환경변수 `GEMINI_API_KEY`, `OPENAI_API_KEY`, `OPENSUBTITLES_API_KEY` 지원, API 키는 로컬 macOS `UserDefaults`에만 저장됩니다)*
- **온라인 자막**: [OpenSubtitles.com Consumers](https://www.opensubtitles.com/en/consumers)에서 API 키 발급 후 입력

## 라이선스

[MIT License](LICENSE)
