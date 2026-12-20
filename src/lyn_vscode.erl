-module(lyn_vscode).

%% The files that `lyne new` writes to .vscode/, so that F5 stops at breakpoints in event handlers

-export([files/0]).

files() ->
    [
        {"launch.json", <<"{
  \"version\": \"0.2.0\",
  \"configurations\": [
    {
      \"name\": \"Lyn: browser only\",
      \"type\": \"chrome\",
      \"request\": \"launch\",
      \"url\": \"http://127.0.0.1:8080\",
      \"webRoot\": \"${workspaceFolder}\",
      \"preLaunchTask\": \"lyne dev\",
      \"skipFiles\": [\"**/_lyn/**\"]
    }
  ]
}
">>},
        {"tasks.json", <<"{
  \"version\": \"2.0.0\",
  \"tasks\": [
    {
      \"label\": \"lyne dev\",
      \"type\": \"shell\",
      \"command\": \"lyne dev --reuse\",
      \"options\": { \"cwd\": \"${workspaceFolder}\" },
      \"isBackground\": true,
      \"problemMatcher\": {
        \"owner\": \"lyn\",
        \"pattern\": { \"regexp\": \"^(__lyn_none__)(\\\\d+)(.*)$\", \"file\": 1, \"line\": 2, \"message\": 3 },
        \"background\": {
          \"activeOnStart\": true,
          \"beginsPattern\": \"^__lyn_none__$\",
          \"endsPattern\": \"\\\\[lyn-erlang\\\\] (Listening|Already running) on\"
        }
      }
    }
  ]
}
">>},
        {"settings.json", <<"{
  \"debug.allowBreakpointsEverywhere\": true
}
">>}
    ].
