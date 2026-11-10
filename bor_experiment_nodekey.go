package main

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/ethereum/go-ethereum/accounts/keystore"
	"github.com/ethereum/go-ethereum/crypto"
)

func main() {
	if len(os.Args) < 3 {
		fatal(fmt.Errorf("usage: bor-nodekey <generate|public-key|import-account> <path> [key-file password-file]"))
	}
	switch os.Args[1] {
	case "generate":
		key, err := crypto.GenerateKey()
		if err != nil {
			fatal(err)
		}
		if err := crypto.SaveECDSA(os.Args[2], key); err != nil {
			fatal(err)
		}
	case "public-key":
		key, err := crypto.LoadECDSA(os.Args[2])
		if err != nil {
			fatal(err)
		}
		fmt.Printf("%x\n", crypto.FromECDSAPub(&key.PublicKey)[1:])
	case "import-account":
		if len(os.Args) != 5 {
			fatal(fmt.Errorf("import-account requires data-dir, key-file and password-file"))
		}
		key, err := crypto.LoadECDSA(os.Args[3])
		if err != nil {
			fatal(err)
		}
		password, err := os.ReadFile(os.Args[4])
		if err != nil {
			fatal(err)
		}
		store := keystore.NewKeyStore(filepath.Join(os.Args[2], "keystore"), keystore.LightScryptN, keystore.LightScryptP)
		account, err := store.ImportECDSA(key, strings.TrimSpace(string(password)))
		if err != nil {
			fatal(err)
		}
		fmt.Println(account.Address.Hex())
	default:
		fatal(fmt.Errorf("unknown action %q", os.Args[1]))
	}
}

func fatal(err error) {
	fmt.Fprintln(os.Stderr, err)
	os.Exit(1)
}
