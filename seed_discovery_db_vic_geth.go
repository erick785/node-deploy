package main

import (
	"fmt"
	"net"
	"os"
	"time"

	"github.com/ethereum/go-ethereum/p2p/enode"
)

func main() {
	if len(os.Args) < 3 {
		fmt.Fprintln(os.Stderr, "usage: seed_discovery_db <database-path> <enode-url>...")
		os.Exit(2)
	}
	db, err := enode.OpenDB(os.Args[1])
	if err != nil {
		fatal(err)
	}
	defer db.Close()
	seen := make(map[enode.ID]bool)
	stamp := time.Now()
	for _, raw := range os.Args[2:] {
		node, err := enode.ParseV4(raw)
		if err != nil {
			fatal(fmt.Errorf("parse %q: %w", raw, err))
		}
		if node.IP().To16() == nil || node.TCP() == 0 || node.UDP() == 0 || !node.IP().Equal(net.ParseIP("127.0.0.1")) {
			fatal(fmt.Errorf("node %s has an invalid loopback endpoint", node.ID()))
		}
		if seen[node.ID()] {
			fatal(fmt.Errorf("duplicate node ID %s", node.ID()))
		}
		seen[node.ID()] = true
		if err := db.UpdateNode(node); err != nil {
			fatal(err)
		}
		if err := db.UpdateLastPongReceived(node.ID(), node.IP(), stamp); err != nil {
			fatal(err)
		}
	}
	seeds := db.QuerySeeds(len(seen), 5*24*time.Hour)
	if len(seeds) == 0 {
		fatal(fmt.Errorf("seeded DB returned no discovery seeds"))
	}
	fmt.Printf("verified %d discovery DB records; QuerySeeds sample returned %d\n", len(seen), len(seeds))
}

func fatal(err error) {
	fmt.Fprintln(os.Stderr, err)
	os.Exit(1)
}
