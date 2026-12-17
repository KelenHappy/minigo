# Mini Go Compiler TODO

對照規格書 [`mini-go-spec.pdf`](./mini-go-spec.pdf) 與目前程式碼狀態整理之待辦清單。

---

## 現況總覽

### 已提供／已完成
- **詞法與語法分析（Sec. 1）**：`mini-go-ocaml/lexer.mll`、`mini-go-ocaml/parser.mly`、`mini-go-ocaml/ast.mli`
- **型別後 AST 定義與改寫（Sec. 3 前置轉換）**：`mini-go-ocaml/tast.mli`、`mini-go-ocaml/rewrite.ml`（已修正骨架中多重回傳巢狀呼叫的錯誤，見下方「Rewrite 骨架修正」）
- **組譯輸出 DSL 與對齊包裝器**：`mini-go-ocaml/x86_64.mli`、`mini-go-ocaml/x86_64.ml`
- **主程式 CLI 與 Debug 輸出**：`mini-go-ocaml/minigo.ml`、`mini-go-ocaml/pretty.ml`

### 本專案實作（已完成）
- **靜態型別檢查（Sec. 2）**：`mini-go-ocaml/typing.ml` 已全部完成（`./test -1` 154/154、`./test -2` 109/109 全數通過）
- **x86-64 程式碼生成（Sec. 3）**：`mini-go-ocaml/compile.ml`（已完成 `main` 進入點、`.data` 字串常數表、常數、一元運算、所有二元運算子與短路求值、`TEblock`、`TEreturn`、`fmt.Print` 輸出與空白規則、區域變數與參數、`TEvars`、`TEassign`、`++`/`--`、`TEif`、`TEfor`、`TEcall`、`TEnew`、左值位址、`*`/`&`/`.` 與 nil 解參考執行期錯誤）。`tests/exec` 34/34 與 `go run` 輸出一致、`tests/exec-fail` 2/2 以非零狀態結束。`fmt.Print` 印出結構體值與結構體指標時與 Go 格式一致（`{...}` / `&{...}`）。結構體賦值依規格 Sec. 3 不在測試範圍，不實作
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

### 已知與 Go 不一致之處
- [x] 回傳路徑分析改為 Go 的 terminating statement 規則（`terminating`，作用在 parsed AST `pf_body` 上）：
  - 區塊須「最後一個敘述」為 terminating（原本的 `has_return` 只要區塊中任一處有 `return` 就接受，因此誤收 `return 1; y++`、`return 1; { }`，Go 皆報 `missing return`）。
  - `if` 須有 `else` 且兩支皆 terminating；無條件的 `for { ... }` 為 terminating（Mini Go 沒有 `break`）。
  - `for { }` 與 `for true { }`／`for (true) { }` 的區分：parser 為 `for { }` 產生的 `true` 位置等於整個 `for` 敘述（起點為 `for` 關鍵字），明寫的條件則起點在 `for` 之後，故比較起始位置即可。
  - 以 14 個邊界案例（`for {}`、`for true {}`、`for (true) {}`、`if/else if/else` 鏈、return 後接敘述、巢狀區塊、三段式 `for` 等）與 `go tool compile` 比對，判定全數一致。

### 錯誤格式確認（Sec. 4）
- [x] 型別錯誤 exit code 為 `1`（已由 `./test -2` 驗證；測試腳本只檢查 exit code，不檢查訊息格式）。
- [x] 錯誤位置格式：規格要求 `file.go:4:6:` 換行接訊息，骨架 `minigo.ml` 的 `report_loc` 卻輸出 OCaml 式的 `File "f.go", line 4, characters 5-6:`。已修改 `report_loc`（欄號 1 起算，同 Go），語法、詞法、型別錯誤皆適用。

---

## 2. 程式碼生成（`mini-go-ocaml/compile.ml`）

依規格書 Sec. 3 實作（`Rewrite` 已消除多重賦值、多重回傳、stack 上結構體與被取址的區域變數）：

### 程式框架與資料段
- [x] 產生進入點 `main`：呼叫 Mini Go 的 `main` 函式，將 `%rax` 設為 `0` 後 `ret`。
- [x] `.data` 區段：收集所有字串字面常數與 `fmt.Print` 所需格式字串（例如 `"%lld"`、`"%s"`、`"true"`、`"false"`、`"<nil>"` 等），並正確處理跳脫字元。
  - [x] 改用 `compile.ml` 的 `gas_string` 輸出（八進位 `\ooo`）：骨架的 `X86_64.string` 用 OCaml `%S`，非 ASCII 位元組會被寫成十進位 `\ddd`，GNU as 卻以八進位讀取，UTF-8 字串（如中文）原本會印成亂碼。

### Stack Frame 與函式呼叫慣例
- [x] 實作參數偏移計算（參數透過 stack 傳入，`%rbp` 上方）與區域變數空間配置（`%rbp` 下方，`v_ofs`）。
  - [x] 區域變數：`alloc_locals` 為每個 `TEvars` 變數配置 8 bytes（`-8(%rbp)`、`-16(%rbp)`…），prologue 以 `subq` 預留 16 對齊的空間；`TEident` 讀值。
  - [x] 參數：呼叫端由左到右求值並依序 push，故第 i 個（0-based，共 n 個）參數在 `16 + 8*(n-1-i)(%rbp)`（`param_ofs`）。這與規格書圖示的順序相反，但保留了 Go 由左到右的引數求值順序。
- [x] 函式 prologue / epilogue 與 `TEreturn`（單一回傳值放入 `%rax` 後跳至 epilogue；多重回傳已由 Rewrite 消除）。
- [x] 函式呼叫：依序將參數 push 上 stack、`call` 目標函式、呼叫後以 `addq` 清理 stack 參數。

### 表達式與記憶體操作
- [x] 常數載入：`int`（64-bit `movabsq`）、`bool`（`0` / `1`）、`nil`（`0`）、`string`（`.data` 位址）。
- [x] 算術與比較運算：`+`、`-`、`*`、`/`、`%`（`cqto` + `idivq`）、`==`、`!=`、`<`、`<=`、`>`、`>=`（一元 `-` 已實作）。
  - [x] 除數為 0 時跳到 `_mg_div_zero`（Go 的 panic 訊息 + `exit(2)`，原本是 SIGFPE 加 core dump）；除數為 −1 時另行處理，因 `idivq` 對 `min_int / -1` 會觸發 SIGFPE，Go 則定義結果為 `min_int`、餘數為 0。
  - [x] 注意字串的 `==` / `!=` 比較需比對字串內容（`strcmp_`），而非僅比指標位址。
- [x] 邏輯運算：`&&`、`||` 實作**短路求值**（short-circuit），以及 `!` 取反（`!` 已實作）。
- [x] 指標與結構體：
  - [x] `TEnew ty`：透過 `calloc_`（推薦，可確保 Go 的零值語意 `zero-initialization`）或 `malloc_` 配置 `s_size`（或 8 bytes）記憶體。
    - 已處理：`calloc_(1, max(s_size, 8))` 後把所有 `string` 槽位（含巢狀結構，`string_slots`）設為指向 `""` 的指標；Rewrite 為被取址變數產生的 `new(int)`/`new(string)`/`new(*T)` 也走同一路徑。
  - [x] 實作左值位址計算（`compile_addr`：`TEident` 用 `leaq`、`*e` 取指標值、`e.f` 在基底位址加 `f_ofs`；`e` 為 `*S` 時先解參考，為 `S` 時遞迴取位址）。結構體型別的運算式以「位址」代表其值。
  - [x] `Uamp`（`compile_addr`）與 `Ustar`（解參考）；每次解參考前檢查 `nil`，跳到共用的 `_mg_nil_deref`：對齊 stack 後 `fprintf(stderr, "panic: ...")` 並 `exit(2)`（`exit` 會先 flush 已印到 stdout 的內容）。
  - [x] ~~結構體整體複製 `*p = *q`~~：規格 Sec. 3 明言不會測「結構體傳值、回傳結構體、結構體賦值」，Rewrite 也直接 assert 拒絕，故不實作（`compile.ml` 保留 `failwith "TODO"`）。

### 敘述與 `fmt.Print`
- [x] `TEvars`：區域變數零值初始化（`0` / `false` / `nil`；`string` 初始化為指向 `""` 的指標，不能是 NULL，否則 `printf` 會印出 `(null)`、`strcmp` 會當掉）。
- [x] `TEassign`（單一賦值）：計算左側位址與右側值後寫入；若左側為 `_`，僅評估右側表達式。
  - [x] 左側為變數或 `_`。
  - [x] 左側為 `*e` / `e.f`：依 gc 的求值順序，左側無函式呼叫時先算右側再算左側位址（`p.x = val()` 在 `p` 為 nil 時先執行 `val` 才 panic；`p.x = change(&p)` 寫入新的 `p`），左側有呼叫時先算左側（`get(o).a = val()` 先呼叫 `get`）。
- [x] `TEincdec`（`++` / `--`）：對 `int` 左值進行加 1 / 減 1。
  - [x] 左值為變數（`incq` / `decq`）。
  - [x] 左值為 `*e` / `e.f`（`incq`/`decq (%rax)`）。
- [x] `TEif`、`TEfor`、`TEblock`、`TEskip`（`TEfor` 採「先跳到條件、條件放迴圈底部」的配置，每圈只有一次條件跳躍）。
- [x] `TEprint`（`fmt.Print`）：
  - [x] 依參數型別呼叫 `printf_`（呼叫前 `%rax` 須歸零）。
  - [x] `int` 印十進位整數、`bool` 印 `true`/`false`、`string` 印字串、`*τ` 印 `<nil>` 或指標位址（非 nil 指標以 `0x%lx` 印出，位址值本來就與 Go 不同）。
  - [x] 結構體依 Go `%v` 規則輸出（`print_value`）：值印 `{f1 f2 ...}`（欄位間一律一個空白、巢狀結構遞迴、空結構 `{}`）；最外層的非 nil `*S` 印 `&{...}`，結構內的指標欄位印 `<nil>` 或位址。
  - [x] `fmt.Print(f(...))`（`f` 回傳 n ≥ 2 個值）：Rewrite 把引數改成 `{ var v1..vn; f(..., &v1..&vn) }`，`compile_print` 先執行該區塊再依序印出 `v1..vn`。
  - [x] 實作 Go `fmt.Print` 空白規則：相鄰兩個參數皆非 `string` 時中間須輸出空白。

### Rewrite 骨架修正（`mini-go-ocaml/rewrite.ml`）
以下為骨架中的明確錯誤，Go 可接受的程式（如 `fmt.Print(swap(two()))`、`return swap(two())`）原本會在執行期 segfault，已最小幅度修正並以 `go run` 比對驗證：
- [x] `many` 處理 `f(g(...))` 時遞迴誤寫成 `many rw f el'`，改為 `many rw g el'`。
- [x] `g(f(...))` 的改寫未檢查 `g` 本身是否回傳多值（漏傳 `g` 的回傳指標參數）；`g` 為多值時改由下一條規則（`many`）處理。
- [x] `return f(g(...))`（兩者皆多值）原本把 `g(...)` 的改寫區塊當成單一引數傳入；新增專門規則先宣告並計算 `g` 的結果。
- [x] `g(f(...))` 改寫後的區塊型別原為 `Tmany []`（`stmt`），改為 `g` 的回傳型別，否則 `fmt.Print(g(f()))` 無法判斷印法、`g(f()) == "s"` 會誤用指標比較而非 `strcmp`。

---

## 3. 建置、測試與作業繳交（Sec. 4）

- [x] **通過測試腳本**：
  - [x] 視需要用 `tests/split.mll` 解開 `syntax/` 與 `typing/` 下的 `.split` 測資（在 `/tmp` 的複本中解開，不動 `tests/`）。
  - [x] `./test -1 <compiler>`（Parsing）全數通過（154/154）。
  - [x] `./test -2 <compiler>`（Static Typing）全數通過（109/109）。
  - [x] `./test -3 <compiler>`（Code Generation：`tests/exec/` 與 `tests/exec-fail/`）全數通過。
    - repo 未附 `tests/exec/*.out`，在 `/tmp` 副本中以 `go run` 產生 `.out` 後跑正式腳本：Compilation / Generated code / Code behavior 皆 36/36；`typing/good` 的 21 個程式也全部可編譯、執行並與 `go run` 一致。待取得官方 `.out` 檔後再確認（另需 `why3-cpulimit`，本機跑時可把 `timeout` 換掉）。
- [x] **Makefile 繳交調整**：
  - [x] 依 Sec. 4 要求，確保執行 `make` 會產生名為 `minigo` 的可執行檔或執行腳本（目前 `mini-go-ocaml/Makefile` 已設定預設產出 `minigo`）。
- [x] **撰寫簡短技術報告**：
  - [x] 說明實作上的技術選擇、已知問題與未完成項目：[`mini-go-ocaml/REPORT.md`](./mini-go-ocaml/REPORT.md)（放在 `mini-go-ocaml/` 內，打包時隨原始碼一起）。
- [x] **壓縮打包**：
  - [x] 以學號為資料夾名稱打包原始碼與報告（不含編譯後產物）並確認可乾淨建置：`112590024.zip`（內含 `112590024/`，git 追蹤的 18 個原始檔與 `REPORT.md`，不含 `.git`、`_build/` 與執行檔）；解壓後 `make` 成功，用其產生的 `minigo` 跑 `./test -all` 三部分皆 100%。
