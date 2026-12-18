#!/bin/zsh
set -eu
cd "$(dirname "$0")/.."
TEST_DIR=$(mktemp -d)
trap 'rm -rf "$TEST_DIR"' EXIT
swiftc -enable-bare-slash-regex -parse-as-library Sources/Clinqy/{Secrets,SQLiteDatabase,DailyBrief,WorkspaceDocuments,GuideStep,DictationPolicy,ScreenText,WorkspaceReplyStyle,WorkspaceModel,WorkspaceMarkup,WorkspaceDiff,WorkspaceTemplate,WorkspaceVisual,WorkspaceInput,WorkspaceSaved,WorkspaceRoutines,WorkspaceTranscript,WorkspaceSearch,WorkspaceSuggestions,ReplySpeech,SpeechNavigation,ReplyLanguage,TalkPolicy,WorkspaceAgentPresets,WorkspaceShortcut}.swift tests/WorkspaceTests.swift tests/WorkspaceDiffTests.swift tests/WorkspaceTemplateTests.swift tests/ReplySpeechTests.swift tests/WorkspaceSuggestionsTests.swift tests/WorkspaceVisualTests.swift tests/WorkspaceDocumentTests.swift tests/DailyBriefTests.swift -o "$TEST_DIR/chats"
"$TEST_DIR/chats"
swiftc -parse-as-library Sources/Clinqy/{Secrets,ServiceConnections,GoogleConnectionTools}.swift tests/GoogleConnectionTests.swift -o "$TEST_DIR/google"
"$TEST_DIR/google"
swiftc -parse-as-library Sources/Clinqy/{Secrets,GuideStep}.swift tests/GuideTests.swift -o "$TEST_DIR/guide"
"$TEST_DIR/guide"
swiftc -parse-as-library Sources/Clinqy/{Secrets,WorkspaceDayPlan}.swift tests/WorkspaceDayPlanTests.swift -o "$TEST_DIR/day-plan"
"$TEST_DIR/day-plan"
