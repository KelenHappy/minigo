# Mini Go Compiler TODO

對照規格書 [`mini-go-spec.pdf`](./mini-go-spec.pdf) 與目前程式碼狀態整理之待辦清單。

---

## 現況總覽

### 已提供／已完成
- **詞法與語法分析（Sec. 1）**：`mini-go-ocaml/lexer.mll`、`mini-go-ocaml/parser.mly`、`mini-go-ocaml/ast.mli`
- **型別後 AST 定義與改寫（Sec. 3 前置轉換）**：`mini-go-ocaml/tast.mli`、`mini-go-ocaml/rewrite.ml`
- **組譯輸出 DSL 與對齊包裝器**：`mini-go-ocaml/x86_64.mli`、`mini-go-ocaml/x86_64.ml`
- **主程式 CLI 與 Debug 輸出**：`mini-go-ocaml/minigo.ml`、`mini-go-ocaml/pretty.ml`

### 進行中（已完成基礎垂直切片：常數、`fmt.Print` 與建置流程）
- **靜態型別檢查（Sec. 2）**：`mini-go-ocaml/typing.ml` 已全部完成（`./test -1` 154/154、`./test -2` 109/109 全數通過）
- **x86-64 程式碼生成（Sec. 3）**：`mini-go-ocaml/compile.ml`（已完成 `main` 進入點、`.data` 字串常數表、常數、一元 `-`/`!`、所有二元運算子與短路求值、`TEblock`、`TEreturn []`、`fmt.Print` 輸出與空白規則、區域變數配置、`TEident` 讀值、`TEvars`、`TEassign` 到變數、變數的 `++`/`--`、`TEif`、`TEfor`、參數、`TEcall`、`TEreturn [e]`）。`tests/exec` 目前 13/34 與 `go run` 輸出一致，其餘全部卡在指標與結構（`results*` 經 Rewrite 後也需要 `*r = e`）
- **作業建置、完整測試與報告（Sec. 4）**（已完成 `mini-go-ocaml/Makefile` 預設產出 `minigo`）

---

## 1. 靜態型別檢查（`mini-go-ocaml/typing.ml`）

依規格書 Sec. 2 建議分三個階段實作：

### Pass 1：註冊所有結構體名稱
- [x] 將所有 `PDstruct` 名稱加入環境，檢查結構體名稱不得重複。
- [x] 先不解析欄位型別，以支援結構體與函式之間的互相遞迴。

### Pass 2：註冊函式簽名與結構體欄位
- [x] **函式宣告（`PDfunction`）**：
  - [x] 檢查函式名稱不得重複。
  - [x] 檢查參數名稱彼此相異（pairwise distinct）。
  - [x] 檢查所有參數型別與回傳型別皆為 well-formed（`Γ ⊢ τ bf`）。
- [x] **結構體欄位（`PDstruct`）**：
  - [x] 檢查欄位名稱彼此相異（pairwise distinct）。
  - [x] 檢查所有欄位型別皆為 well-formed（`Γ ⊢ τ bf`）。
  - [x] 建立 `structure.s_fields`、`structure.s_list`，並計算各欄位偏移 `f_ofs` 與總大小 `s_size`（每欄位依 64-bit word 或巢狀結構體大小配置）。

### Pass 3：遞迴結構體、全域檢查與函式主體型別檢查
- [x] **無窮遞迴結構體檢查**：禁止結構體 `S` 未經指標 `*` 直接或間接包含型別 `S` 的欄位。
- [x] **全域規範檢查**：
  - [x] 必須存在無參數且無回傳值的 `main` 函式。
  - [x] `import "fmt"` 必須與程式中是否至少使用一次 `fmt.Print` 充要一致（缺 `import` 或未用到都要報錯）。
- [x] **表達式與左值（`Γ ⊢ e : τ` / `Γ ⊢l e : τ`）**：
  - [x] 常數（`int`、`bool`、`string`）與 `nil`（`Tnil`）。
  - [x] 變數存取 `x`：標記 `v_used <- true`，且 `_` 不得作為右值讀取。
  - [x] 欄位存取 `e.x`：支援 `S` 與 `*S`（`e ≠ nil`），並正確判定左值性。
  - [x] 一元運算：`-e`（`int`，已實作）、`!e`（`bool`，已實作）、`*e`（`*τ` 且 `e ≠ nil`，為左值）、`&e`（`e` 須為左值，並將底層變數標記 `v_addr <- true` 供 `Rewrite` 使用）。
  - [x] `new(S)`：檢查 `S` 存在，轉為 `TEnew (Tstruct s)`（型別 `*S`）。
  - [x] 二元運算：`==`/`!=`（同型別且至少一側非 `nil`）、`<`/`<=`/`>`/`>=`（`int`）、`+`/`-`/`*`/`/`/`%`（`int`）、`&&`/`||`（`bool`）。
  - [x] 函式呼叫 `f(...)` 與複合呼叫 `f(g(...))`：檢查參數數量與型別；單純作為表達式時只允許回傳恰好 1 個值；保留 `f(g(...))` 的 `TEcall` 結構給 `Rewrite` 展開。
- [x] **敘述（`Γ ⊢ s`）**：
  - [x] `e++` / `e--`（`e` 須為 `int` 左值）。
  - [x] `fmt.Print(...)`（已實作）與 `fmt.Print(f(...))`（`n ≥ 2`），並記錄使用了 `fmt.Print`。
  - [x] 多重賦值 `lv1, ... = e1, ...` 與 `lv1, ... = f(...)`（左側須為左值，處理 `_`）。
  - [x] `if` / `for` 條件型別須為 `bool`。
  - [x] `return` / `return f(...)` 回傳值數量與型別須符合函式宣告。
  - [x] 區塊變數宣告（`var` 與 `:=`）：同 block 內變數名稱不可重複（`_` 例外）、初值為 `nil` 時不可省略型別推導。
  - [x] 檢查所有引入的區域變數（`_` 除外）皆有被使用（`v_used = true`）。
  - [x] **Return 路徑分析**：若函式回傳值數量 `m > 0`，所有控制流分支都必須到達 `return`。

### 已知與 Go 不一致之處（測試未涵蓋，待決定是否處理）
- [ ] 回傳路徑分析：函式最後一個敘述是無條件的 `for { ... }` 時，Go 視為 terminating statement 而接受，但 `has_return` 會報 `missing return`。注意 parser 已把 `for { }` 改寫成 `for true { }`，而 Go 會拒絕明寫的 `for true { }`，兩者在 AST 上無法區分。

### 錯誤格式確認（Sec. 4）
- [x] 確認型別錯誤輸出位置格式與 exit code 為 `1`（依 `minigo.ml` / 測試腳本需求核對 `report_loc`；已由 `./test -2` 驗證）。

---

## 2. 程式碼生成（`mini-go-ocaml/compile.ml`）

依規格書 Sec. 3 實作（`Rewrite` 已消除多重賦值、多重回傳、stack 上結構體與被取址的區域變數）：

### 程式框架與資料段
- [x] 產生進入點 `main`：呼叫 Mini Go 的 `main` 函式，將 `%rax` 設為 `0` 後 `ret`。
- [x] `.data` 區段：收集所有字串字面常數與 `fmt.Print` 所需格式字串（例如 `"%lld"`、`"%s"`、`"true"`、`"false"`、`"<nil>"` 等），並正確處理跳脫字元。

### Stack Frame 與函式呼叫慣例
- [x] 實作參數偏移計算（參數透過 stack 傳入，`%rbp` 上方）與區域變數空間配置（`%rbp` 下方，`v_ofs`）。
  - [x] 區域變數：`alloc_locals` 為每個 `TEvars` 變數配置 8 bytes（`-8(%rbp)`、`-16(%rbp)`…），prologue 以 `subq` 預留 16 對齊的空間；`TEident` 讀值。
  - [x] 參數：呼叫端由左到右求值並依序 push，故第 i 個（0-based，共 n 個）參數在 `16 + 8*(n-1-i)(%rbp)`（`param_ofs`）。這與規格書圖示的順序相反，但保留了 Go 由左到右的引數求值順序。
- [x] 函式 prologue / epilogue 與 `TEreturn`（單一回傳值放入 `%rax` 後跳至 epilogue；多重回傳已由 Rewrite 消除）。
- [x] 函式呼叫：依序將參數 push 上 stack、`call` 目標函式、呼叫後以 `addq` 清理 stack 參數。

### 表達式與記憶體操作
- [x] 常數載入：`int`（64-bit `movabsq`）、`bool`（`0` / `1`）、`nil`（`0`）、`string`（`.data` 位址）。
- [x] 算術與比較運算：`+`、`-`、`*`、`/`、`%`（`cqto` + `idivq`）、`==`、`!=`、`<`、`<=`、`>`、`>=`（一元 `-` 已實作）。
  - [x] 注意字串的 `==` / `!=` 比較需比對字串內容（`strcmp_`），而非僅比指標位址。
- [x] 邏輯運算：`&&`、`||` 實作**短路求值**（short-circuit），以及 `!` 取反（`!` 已實作）。
- [ ] 指標與結構體：
  - [ ] `TEnew ty`：透過 `calloc_`（推薦，可確保 Go 的零值語意 `zero-initialization`）或 `malloc_` 配置 `s_size`（或 8 bytes）記憶體。
    - 注意：`calloc` 清零後 `string` 欄位會是 NULL，須另外把 `string` 欄位（含巢狀結構）與 `new(string)` 的內容設為指向 `""` 的指標（同 `TEvars`）。
  - [ ] 實作左值位址計算（`TEident`、`Ustar`、`TEdot`）：區分「取位址」與「取值」，以支援賦值、欄位寫入與 `&`。
  - [ ] `Uamp`（取欄位或物件位址）與 `Ustar`（解參考，若為 `nil` 須觸發執行期錯誤）。

### 敘述與 `fmt.Print`
- [x] `TEvars`：區域變數零值初始化（`0` / `false` / `nil`；`string` 初始化為指向 `""` 的指標，不能是 NULL，否則 `printf` 會印出 `(null)`、`strcmp` 會當掉）。
- [ ] `TEassign`（單一賦值）：計算左側位址與右側值後寫入；若左側為 `_`，僅評估右側表達式。
  - [x] 左側為變數或 `_`。
  - [ ] 左側為 `*e` / `e.f`（需配合左值位址計算）。
- [ ] `TEincdec`（`++` / `--`）：對 `int` 左值進行加 1 / 減 1。
  - [x] 左值為變數（`incq` / `decq`）。
  - [ ] 左值為 `*e` / `e.f`（需配合左值位址計算）。
- [x] `TEif`、`TEfor`、`TEblock`、`TEskip`（`TEfor` 採「先跳到條件、條件放迴圈底部」的配置，每圈只有一次條件跳躍）。
- [x] `TEprint`（`fmt.Print`）：
  - [x] 依參數型別呼叫 `printf_`（呼叫前 `%rax` 須歸零）。
  - [x] `int` 印十進位整數、`bool` 印 `true`/`false`、`string` 印字串、`*τ` 印 `<nil>` 或指標位址（`<nil>` 已驗證，非 nil 指標待整合 `new`/`&` 後驗證）。
  - [x] 實作 Go `fmt.Print` 空白規則：相鄰兩個參數皆非 `string` 時中間須輸出空白。

---

## 3. 建置、測試與作業繳交（Sec. 4）

- [ ] **通過測試腳本**：
  - [ ] 視需要用 `tests/split.mll` 解開 `syntax/` 與 `typing/` 下的 `.split` 測資。
  - [ ] `./test -1 <compiler>`（Parsing）全數通過。
  - [ ] `./test -2 <compiler>`（Static Typing）全數通過。
  - [ ] `./test -3 <compiler>`（Code Generation：`tests/exec/` 與 `tests/exec-fail/`）全數通過。
- [x] **Makefile 繳交調整**：
  - [x] 依 Sec. 4 要求，確保執行 `make` 會產生名為 `minigo` 的可執行檔或執行腳本（目前 `mini-go-ocaml/Makefile` 已設定預設產出 `minigo`）。
- [ ] **撰寫簡短技術報告**：
  - [ ] 說明實作上的技術選擇、已知問題與未完成項目（ASCII / Markdown / PDF）。
- [ ] **壓縮打包**：
  - [ ] 以學號為資料夾名稱打包原始碼與報告（不含編譯後產物）並確認可乾淨建置。
