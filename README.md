# ClaudeUsage

macOS 메뉴바에서 Claude 플랜 사용 한도를 가로 막대 3개로 보여 주는 앱.

- 위에서부터 세션(5시간), 모든 모델(주간), Fable(주간) 사용률
- 드롭다운에서 항목을 클릭하면 그 항목의 %가 막대 옆 숫자로 표시되고, 해당 막대가 노란색으로 강조됨
- 5분마다 자동 갱신, 각 항목의 리셋 시각 표시

## 설치

1. [Releases](../../releases)에서 `ClaudeUsage.dmg`를 받아 열고 `ClaudeUsage.app`을 Applications로 옮김
2. 서명되지 않은 앱이라 첫 실행이 차단됨. 터미널에서 아래를 실행한 뒤 앱을 엶

   ```sh
   xattr -dr com.apple.quarantine /Applications/ClaudeUsage.app
   ```
3. 키체인 접근 허용 창이 뜨면 "항상 허용"

## 요구 사항과 제약

- macOS 12 이상 (arm64 / x86_64). macOS 27에서 동작 확인
- Claude Code에 로그인된 Mac에서만 동작. 키체인의 `Claude Code-credentials` 항목에서 `claudeAiOauth` 토큰을 읽어 사용량을 조회하며, 토큰을 저장하거나 다른 곳으로 보내지 않음
- 사용량 조회 주소(`api.anthropic.com/api/oauth/usage`)는 공식 문서에 없는 경로라 예고 없이 바뀔 가능성이 있음
- 토큰이 만료되면 "로그인 만료 (HTTP 401)"가 표시됨. Claude Code를 한 번 실행하면 갱신됨
- Anthropic 공식 제품이 아님

## 빌드

Xcode Command Line Tools 필요.

```sh
./build.sh          # build/ClaudeUsage.app, build/ClaudeUsage.dmg 생성
```

기본 SDK 경로는 `build.sh`에 `MacOSX26.5.sdk`로 지정돼 있음. 다른 SDK를 쓰려면 `SDKROOT_OVERRIDE=$(xcrun --show-sdk-path) ./build.sh`.
