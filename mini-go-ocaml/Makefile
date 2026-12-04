
EXE=./minigo.exe

all: minigo

minigo: $(EXE)
	cp -f $(EXE) minigo

test: minigo test.go
	go run test.go
	./minigo --debug test.go
	gcc -g -no-pie test.s -o test
	./test

$(EXE): *.ml* dune dune-project
	dune build @all

.PHONY: all clean test
clean:
	dune clean
	rm -f minigo test test.s
