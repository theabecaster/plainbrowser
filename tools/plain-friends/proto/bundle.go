package proto

import (
	"bytes"
	"sort"
)

// BundleEnvelope is one envelope of a bundle as the hash sees it.
type BundleEnvelope struct {
	DeviceID ID
	PrekeyID ID
	Class    uint8
	Notify   uint8
	Enc      []byte
	CT       []byte
}

// BundleHash is the bundle hash (messages-api §5).
func BundleHash(client, conv ID, version uint64, membershipHash []byte, retractSeq uint64, excluded []ID, envs []BundleEnvelope) []byte {
	ex := append([]ID(nil), excluded...)
	SortIDs(ex)
	es := append([]BundleEnvelope(nil), envs...)
	sort.Slice(es, func(i, j int) bool { return bytes.Compare(es[i].DeviceID[:], es[j].DeviceID[:]) < 0 })
	w := Writer{}
	w.Label(LabelBundle)
	w.ID(client)
	w.ID(conv)
	w.U64(version)
	w.Raw(membershipHash)
	w.U64(retractSeq)
	w.U8(uint8(len(ex)))
	for _, e := range ex {
		w.ID(e)
	}
	w.U16(uint16(len(es)))
	for _, e := range es {
		w.ID(e.DeviceID)
		w.ID(e.PrekeyID)
		w.U8(e.Class)
		w.U8(e.Notify)
		w.Raw(e.Enc)
		w.U32(uint32(len(e.CT)))
		w.Raw(e.CT)
	}
	return Sha256(w.B)
}
