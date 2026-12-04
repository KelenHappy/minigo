# AI 開發手冊（AGENTS.md）

給首次進入本專案的 AI 開發助手之必讀規範與開發指南。

---

## 第一步：開始前必讀

如果你尚未看過本專案，請先依序閱讀以下三個檔案，再進行任何修改：
1. **本手冊** [`AGENTS.md`](./AGENTS.md) — 專案禁忌、架構與工作流程
2. **進度與待辦** [`TODO.md`](./TODO.md) — 目前已完成與尚未實作的項目清單
3. **語言與作業規格** [`mini-go-spec.pdf`](./mini-go-spec.pdf) — 語法、靜態型別規則、x86-64 生成規範與繳交要求

---

## 絕對禁止事項（紅線）

1. **禁止修改 `test` 與 `tests/` 內的任何檔案**
   - 不可編輯根目錄的 [`test`](./test) 腳本，也不可編輯或增刪 [`tests/`](./tests) 目錄下的任何檔案（包含 `.go`、`.split`、`test`、`Makefile`、`.gitignore`、`README.md`、`split.mll` 等）。
   - **禁止直接在 `tests/` 內產生任何暫存或編譯輸出檔**：不可在 `tests/` 內解壓 `.split`，也不可直接對 `tests/` 內的 `.go` 檔執行會輸出 `.s` / `a.out` / `out` 的指令。
   - 若要跑 codegen 測試或解開 `.split` 測資，**一律先複製到 `/tmp`（例如 `/tmp/minigo_test/`）再執行與清理**。
   - 只讀指令（不產生輸出檔）如 `--parse-only`、`--type-only` 可直接讀取 `tests/` 內檔案。

2. **不要在專案根目錄新增 `Makefile`**
   - 請直接使用既有的 [`mini-go-ocaml/Makefile`](./mini-go-ocaml/Makefile) 進行建置與清理，不要在根目錄另建 `Makefile` 或複製二進位檔到根目錄。

3. **不要隨意修改既定骨架檔案**
   - 以下檔案為課程提供之骨架，開發重心應放在 [`mini-go-ocaml/typing.ml`](./mini-go-ocaml/typing.ml) 與 [`mini-go-ocaml/compile.ml`](./mini-go-ocaml/compile.ml)：
     - `lexer.mll`、`parser.mly`、`ast.mli`、`tast.mli`、`rewrite.ml`、`x86_64.mli`、`x86_64.ml`、`minigo.ml`、`pretty.ml`
   - 除非確認存在明確需求或錯誤，否則不要更動這些骨架介面。

4. **不要破壞 `.gitignore` 對 `test` 腳本的追蹤**
   - [`mini-go-ocaml/Makefile`](./mini-go-ocaml/Makefile) 會產生 `mini-go-ocaml/test` 執行檔，因此在 [`.gitignore`](./.gitignore) 必須維持寫成 `/mini-go-ocaml/test`，切勿改成全域 `test` 而誤忽略根目錄的 `test` 或 `tests/test` 腳本。

5. **不要自己加 test**
   - 未經使用者要求，不要自行新增測試（測試程式、測試腳本、測試產生器或 fuzzer 等），也不要主動提議做這類額外測試；驗證以既有的 [`tests/`](./tests) 測資與 `go run` 比對為準。

---

## 專案架構與編譯管線

主程式碼位於 [`mini-go-ocaml/`](./mini-go-ocaml)：

- **編譯管線**（定義於 [`mini-go-ocaml/minigo.ml`](./mini-go-ocaml/minigo.ml)）：
  `Lexer` → `Parser` (`Ast.pfile`) → `Typing.file` (`Tast.tfile`) → `Rewrite.file` (`Tast.tfile`) → `Compile.file` (`X86_64.program`)
- **關鍵模組職責**：
  - `lexer.mll` / `parser.mly`：詞法與語法分析，於 parsing 階段消除 `for`、`if`、`:=` 等語法糖。
  - `typing.ml`：三階段靜態型別檢查，並標記 `v_used`、`v_addr`、`s_size`、`f_ofs` 等欄位。
  - `rewrite.ml`（已實作）：將多重賦值、多重回傳值、stack 上的 `struct` 與被 `&` 取址的變數改寫為單一賦值/指標/heap 配置，簡化 codegen。
  - `compile.ml`：產生 x86-64 組合語言，搭配 `x86_64.ml` 與 `aligned_call_wrapper` 呼叫 C 函式庫（`malloc_`、`calloc_`、`printf_`、`strcmp_`）。

---

## 常用開發與測試指令

```bash
# 編譯出 mini-go-ocaml/minigo
make -C mini-go-ocaml

# 執行 mini-go-ocaml/test.go 並與 go run 比對輸出
make -C mini-go-ocaml test

# 清理建置產物
make -C mini-go-ocaml clean

# 唯讀測試（不會在 tests/ 產生檔案）
./mini-go-ocaml/minigo --parse-only tests/syntax/good/syntax1.go
./mini-go-ocaml/minigo --type-only tests/typing/bad/missing_import.go
```

執行 codegen 比對測試（在 `/tmp` 中進行，不污染 `tests/`）：
```bash
mkdir -p /tmp/minigo_test && cp tests/exec/hello_world.go /tmp/minigo_test/
./mini-go-ocaml/minigo /tmp/minigo_test/hello_world.go
gcc -no-pie /tmp/minigo_test/hello_world.s -o /tmp/minigo_test/hello_world
diff -u <(go run /tmp/minigo_test/hello_world.go) <(/tmp/minigo_test/hello_world)
```

---

## 開發規範與已知注意事項

1. **推進順序**：依 [`mini-go-spec.pdf`](./mini-go-spec.pdf) 建議與 [`TODO.md`](./TODO.md) 階段循序實作（輸出 → 二元運算 → 區域變數與控制流 → 函式與多重回傳 → 結構體與指標）。
2. **分段推進，不要一口氣做完**：每次只實作 [`TODO.md`](./TODO.md) 中 **1～2 個勾選項**（加上它們必要的前置工作），然後**停下來**：
   - 重新建置（`make -C mini-go-ocaml`），確認 `./test -1`、`./test -2` 沒有退步，並在 `/tmp` 用新寫的小程式與既有可通過的 `tests/exec` 測資，和 `go run` 的輸出比對。
   - 更新 `TODO.md`，向使用者回報這一段做了什麼、怎麼驗證的，以及下一段預計做什麼。
   - **等使用者確認後才繼續下一段**，避免一次改動太多、壞掉時難以定位。
3. **進度同步**：每完成一個階段的功能並驗證通過後，務必同步更新 [`TODO.md`](./TODO.md) 的勾選狀態與現況說明。
4. **尚未實作的語法構件**：在 `typing.ml` / `compile.ml` 中先保留 `failwith "TODO: ..."`（exit code 2），不要誤拋 `Typing.Error`（exit code 1）而混淆型別錯誤測試。
5. **實作細節提醒**：
   - **64-bit 整數邊界**：`lexer.mll` 允許 `-9223372036854775808`（`Int64.min_int`），須允許 `Uneg (PEconstant (Cint Int64.min_int))` 但拒絕單獨出現的 `Int64.min_int` 字面值；codegen 載入 64-bit 常數請用 `movabsq`。
   - **C 符號衝突**：Mini Go 函式標籤已加上 `_mg_` 前綴（如 `_mg_main`），避免與 C 的 `main`、`printf`、`malloc`、`calloc`、`strcmp` 衝突。
   - **`fmt.Print` 規則**：`nil` 印 `<nil>`，字串透過 `"%s"` 印出，相鄰兩個非 `string` 參數之間須補一個空白。
   - **結束檢查**：每次修改後執行 `git status -s`，確認沒有改動 `test` 或 `tests/` 內的任何檔案。
