package main

import (
	"encoding/hex"
	"fmt"
	"os"

	"github.com/scroll-tech/go-ethereum/crypto"
)

func main() {
	if len(os.Args) != 3 {
		fmt.Fprintln(os.Stderr, "usage: scroll-experiment-identity <node-key-file> <p2p-port>")
		os.Exit(2)
	}
	key, err := crypto.LoadECDSA(os.Args[1])
	if err != nil {
		fatal(err)
	}
	port := os.Args[2]
	publicKey := crypto.FromECDSAPub(&key.PublicKey)[1:]
	id := crypto.Keccak256(publicKey)
	url := fmt.Sprintf("enode://%s@127.0.0.1:%s?discport=%s", hex.EncodeToString(publicKey), port, port)
	fmt.Printf("%s %s\n", hex.EncodeToString(id), url)
}

func fatal(err error) {
	fmt.Fprintln(os.Stderr, err)
	os.Exit(1)
}
