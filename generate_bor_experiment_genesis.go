package main

import (
	"encoding/json"
	"fmt"
	"math/big"
	"os"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core"
	"github.com/ethereum/go-ethereum/core/types"
)

func main() {
	if len(os.Args) != 6 {
		fatal(fmt.Errorf("usage: generate-genesis <source> <output> <chain-id> <sprint-length> <signer-address>"))
	}
	chainID, ok := new(big.Int).SetString(os.Args[3], 10)
	if !ok || chainID.Sign() <= 0 {
		fatal(fmt.Errorf("invalid chain ID"))
	}
	sprint, ok := new(big.Int).SetString(os.Args[4], 10)
	if !ok || !sprint.IsUint64() || sprint.Uint64() < 256 {
		fatal(fmt.Errorf("sprint length must be at least 256"))
	}
	if !common.IsHexAddress(os.Args[5]) {
		fatal(fmt.Errorf("invalid signer address"))
	}
	input, err := os.Open(os.Args[1])
	if err != nil {
		fatal(err)
	}
	genesis := new(core.Genesis)
	err = json.NewDecoder(input).Decode(genesis)
	closeErr := input.Close()
	if err != nil {
		fatal(err)
	}
	if closeErr != nil {
		fatal(closeErr)
	}
	if genesis.Config == nil || genesis.Config.Bor == nil || genesis.Alloc == nil {
		fatal(fmt.Errorf("source must include Bor config and predeployed Bor contracts"))
	}
	genesis.Config.ChainID = chainID
	genesis.Config.Bor.Sprint = map[string]uint64{"0": sprint.Uint64()}
	genesis.Alloc[common.HexToAddress(os.Args[5])] = types.Account{
		Balance: new(big.Int).Exp(big.NewInt(10), big.NewInt(30), nil),
	}
	file, err := os.Create(os.Args[2])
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
