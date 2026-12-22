package model

import "github.com/shirou/gopsutil/v3/net"

type IOCountersStat struct {
	Name        string `json:"name"`        // interface name
	BytesSent   uint64 `json:"bytesSent"`   // number of bytes sent
	BytesRecv   uint64 `json:"bytesRecv"`   // number of bytes received
	PacketsSent uint64 `json:"packetsSent"` // number of packets sent
	PacketsRecv uint64 `json:"packetsRecv"` // number of packets received
	Errin       uint64 `json:"errin"`       // total number of errors while receiving
	Errout      uint64 `json:"errout"`      // total number of errors while sending
	Dropin      uint64 `json:"dropin"`      // total number of incoming packets which were dropped
	Dropout     uint64 `json:"dropout"`     // total number of outgoing packets which were dropped (always 0 on OSX and BSD)
	Fifoin      uint64 `json:"fifoin"`      // total number of FIFO buffers errors while receiving
	Fifoout     uint64 `json:"fifoout"`     // total number of FIFO buffers errors while sending
	State       string `json:"state"`
	Time        int64  `json:"time"`
}

// IOCountersFromGopsutil copies field by field. Do not cast with unsafe.Pointer: the gopsutil
// struct is smaller (no State/Time), so the cast reads past the source (CasaOS #2581).
func IOCountersFromGopsutil(n net.IOCountersStat) IOCountersStat {
	return IOCountersStat{
		Name:        n.Name,
		BytesSent:   n.BytesSent,
		BytesRecv:   n.BytesRecv,
		PacketsSent: n.PacketsSent,
		PacketsRecv: n.PacketsRecv,
		Errin:       n.Errin,
		Errout:      n.Errout,
		Dropin:      n.Dropin,
		Dropout:     n.Dropout,
		Fifoin:      n.Fifoin,
		Fifoout:     n.Fifoout,
	}
}
