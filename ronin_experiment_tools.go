package main

import (
	"encoding/json"
	"fmt"
	"math/big"
	"net"
	"os"
	"strconv"
	"time"

	"github.com/ethereum/go-ethereum/core"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/ethereum/go-ethereum/p2p/enode"
)

func main() {
	if err := run(); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func run() error {
	if len(os.Args) < 3 {
		return fmt.Errorf("usage: tools key PATH PORT | genesis PATH SIGNERKEY | seed PATH URL...")
	}
	switch os.Args[1] {
	case "key":
		if len(os.Args) != 4 {
			return fmt.Errorf("key requires path and port")
		}
		if _, err := os.Stat(os.Args[2]); !os.IsNotExist(err) {
			return fmt.Errorf("key output is not a new path")
		}
		port, err := strconv.ParseUint(os.Args[3], 10, 16)
		if err != nil || port == 0 {
			return fmt.Errorf("invalid port")
		}
		key, err := crypto.GenerateKey()
		if err != nil {
			return err
		}
		if err := crypto.SaveECDSA(os.Args[2], key); err != nil {
			return err
		}
		n := enode.NewV4(&key.PublicKey, net.ParseIP("127.0.0.1"), int(port), int(port))
		return json.NewEncoder(os.Stdout).Encode(map[string]string{"peer_id": n.ID().String(), "enode": n.URLv4(), "address": crypto.PubkeyToAddress(key.PublicKey).Hex()})
	case "genesis":
		if len(os.Args) != 4 {
			return fmt.Errorf("genesis requires output and signer key")
		}
		key, err := crypto.LoadECDSA(os.Args[3])
		if err != nil {
			return err
		}
		g := core.DeveloperGenesisBlock(1, 30000000, crypto.PubkeyToAddress(key.PublicKey))
		g.Config.ChainID = big.NewInt(1714)
		data, err := json.MarshalIndent(g, "", "  ")
		if err != nil {
			return err
		}
		return os.WriteFile(os.Args[2], data, 0600)
	case "seed":
		db, err := enode.OpenDB(os.Args[2])
		if err != nil {
			return err
		}
		defer db.Close()
		seen := make(map[enode.ID]bool)
		for _, url := range os.Args[3:] {
			n, err := enode.ParseV4(url)
			if err != nil {
				return err
			}
			if !n.IP().IsLoopback() || n.TCP() == 0 || n.UDP() == 0 || seen[n.ID()] {
				return fmt.Errorf("invalid/duplicate seed")
			}
			seen[n.ID()] = true
			if err := db.UpdateNode(n); err != nil {
				return err
			}
			if err := db.UpdateLastPongReceived(n.ID(), n.IP(), time.Now()); err != nil {
				return err
			}
			if got := db.Node(n.ID()); got == nil || got.URLv4() != n.URLv4() {
				return fmt.Errorf("seed readback mismatch")
			}
		}
		seeds := db.QuerySeeds(len(seen), 24*time.Hour)
		if len(seeds) == 0 {
			return fmt.Errorf("native QuerySeeds returned no records")
		}
		fmt.Printf("Verified %d discovery DB records; native QuerySeeds returned %d\n", len(seen), len(seeds))
		return nil
	default:
		return fmt.Errorf("unknown command")
	}
}
