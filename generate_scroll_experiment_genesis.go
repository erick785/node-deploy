package main

import (
	"encoding/json"
	"fmt"
	"math/big"
	"os"

	"github.com/scroll-tech/go-ethereum/common"
	"github.com/scroll-tech/go-ethereum/core"
	"github.com/scroll-tech/go-ethereum/params"
)

func main() {
	if len(os.Args) != 4 {
		fmt.Fprintln(os.Stderr, "usage: generate-scroll-genesis <output> <chain-id> <signer-address>")
		os.Exit(2)
	}
	chainID, ok := new(big.Int).SetString(os.Args[2], 10)
	if !ok || chainID.Sign() <= 0 || !common.IsHexAddress(os.Args[3]) {
		fmt.Fprintln(os.Stderr, "invalid chain ID or Clique signer address")
		os.Exit(2)
	}
	genesis := core.DeveloperGenesisBlock(1, 15_000_000, common.HexToAddress(os.Args[3]))
	genesis.Config.ChainID = chainID
	genesis.Config.Scroll = params.ScrollConfig{UseZktrie: true}
	file, err := os.Create(os.Args[1])
	if err != nil {
		fatal(err)
	}
	encoder := json.NewEncoder(file)
	encoder.SetIndent("", "  ")
	if err := encoder.Encode(genesis); err != nil {
		file.Close()
		fatal(err)
	}
	if err := file.Close(); err != nil {
		fatal(err)
	}
}

func fatal(err error) {
	fmt.Fprintln(os.Stderr, err)
	os.Exit(1)
}
