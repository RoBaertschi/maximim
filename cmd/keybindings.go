package main

import (
	"context"
	"fmt"
	"log/slog"
	"os/exec"

	"cgit.robaertschi.me/maximim/external/xkb"
	"cgit.robaertschi.me/maximim/proto"
)

type KeybindingAction uint

const (
	KBAFocusLeft KeybindingAction = iota
	KBAFocusRight
	KBAFocusUp
	KBAFocusDown

	KBAMoveLeftDown

	KBALaunchFoot
	KBACloseWindow

	KDB_Max
)

//go:generate go tool stringer -type=KeybindingAction -trimprefix KBA

type KeybindingSeatData struct {
	Keybinding  *Keybinding
	Keybindings *Keybindings
	XkbBinding  proto.RiverXkbBindingV1
}

// HandleRiverXkbBindingV1Pressed implements [proto.RiverXkbBindingV1Data].
func (k *KeybindingSeatData) HandleRiverXkbBindingV1Pressed(ctx context.Context) {
	slog.InfoContext(ctx, "pressed", "action", k.Keybinding.Action)

	wm := ctx.Value(WindowManagerContextKey).(*WindowManager)

	switch k.Keybinding.Action {
	case KBAFocusLeft:
		if wm.FocusedWindow == nil {
			return
		}

		if prev := wm.FocusedWindow.Parent.Prev(); prev != nil {
			if prev.Windows.First == nil {
				panic(fmt.Sprintf("FocusLeft: WindowStack without windows: %v", prev))
			}
			wm.SetFocused(prev.Windows.First)
		}
	case KBAFocusRight:
		if wm.FocusedWindow == nil {
			return
		}

		if next := wm.FocusedWindow.Parent.Next(); next != nil {
			if next.Windows.First == nil {
				panic(fmt.Sprintf("FocusRight: WindowStack without windows: %v", next))
			}
			wm.SetFocused(next.Windows.First)
		}
	case KBAFocusUp:
		if wm.FocusedWindow == nil {
			return
		}

		if up := wm.FocusedWindow.Prev(); up != nil {
			wm.SetFocused(up)
		}
	case KBAFocusDown:
		if wm.FocusedWindow == nil {
			return
		}

		if down := wm.FocusedWindow.Next(); down != nil {
			wm.SetFocused(down)
		}
	case KBAMoveLeftDown:
		if wm.FocusedWindow == nil {
			return
		}

		if prev := wm.FocusedWindow.Parent.Prev(); prev != nil {
			window := wm.FocusedWindow
			wm.FocusedWindow.Parent.RemoveWindow(ctx, window)
			prev.InsertWindow(ctx, window, WindowStackInsertAtBottom)
		}
	case KBALaunchFoot:
		fishCmd := exec.Command("foot")
		err := fishCmd.Start()
		if err != nil {
			slog.ErrorContext(ctx, "could not launch process", "err", err, "cmd", fishCmd)
		}
	case KBACloseWindow:
		wm.ManagementQueue = append(wm.ManagementQueue, func(ctx context.Context, wm *WindowManager) {
			if wm.FocusedWindow != nil {
				wm.FocusedWindow.Close()
			}
		})

	case KDB_Max:
		// _Max is not a valid action, it is only there for array sizes
		fallthrough
	default:
		panic(fmt.Sprintf("unexpected main.KeybindingAction: %#v", k.Keybinding.Action))
	}
}

// HandleRiverXkbBindingV1Released implements [proto.RiverXkbBindingV1Data].
func (k *KeybindingSeatData) HandleRiverXkbBindingV1Released(ctx context.Context) {
}

// HandleRiverXkbBindingV1StopRepeat implements [proto.RiverXkbBindingV1Data].
func (k *KeybindingSeatData) HandleRiverXkbBindingV1StopRepeat(ctx context.Context) {
}

type Keybinding struct {
	Action    KeybindingAction
	Sym       xkb.KeySym
	Modifiers uint32
	SeatData  map[*Seat]*KeybindingSeatData
}

var defaultBindings [KDB_Max]Keybinding = [KDB_Max]Keybinding{
	KBAFocusLeft:  {Sym: xkb.KeySymh, Modifiers: proto.RiverSeatV1ModifiersShift},
	KBAFocusRight: {Sym: xkb.KeySyml, Modifiers: proto.RiverSeatV1ModifiersShift},
	KBAFocusUp:    {Sym: xkb.KeySymk, Modifiers: proto.RiverSeatV1ModifiersShift},
	KBAFocusDown:  {Sym: xkb.KeySymj, Modifiers: proto.RiverSeatV1ModifiersShift},

	KBAMoveLeftDown: {Sym: xkb.KeySymj, Modifiers: proto.RiverSeatV1ModifiersShift | proto.RiverSeatV1ModifiersCtrl},
	KBALaunchFoot:   {Sym: xkb.KeySymReturn, Modifiers: proto.RiverSeatV1ModifiersShift},
	KBACloseWindow:  {Sym: xkb.KeySymq, Modifiers: proto.RiverSeatV1ModifiersShift},
}

type Keybindings struct {
	Bindings [KDB_Max]Keybinding
}

func NewKeybindings() *Keybindings {
	bindings := &Keybindings{}

	for i, defaultBinding := range defaultBindings {
		bindings.Bindings[i] = defaultBinding
		bindings.Bindings[i].Action = KeybindingAction(i)
		bindings.Bindings[i].SeatData = make(map[*Seat]*KeybindingSeatData)
	}

	return bindings
}

func (k *Keybindings) InstallOnSeat(ctx context.Context, seat *Seat) {
	wm := ctx.Value(WindowManagerContextKey).(*WindowManager)

	for i := range k.Bindings {
		binding := &k.Bindings[i]
		xkbBinding := wm.XkbBindings.GetXkbBinding(seat.RiverSeatV1, uint32(binding.Sym), binding.Modifiers)

		data := &KeybindingSeatData{
			Keybinding:  binding,
			Keybindings: k,
			XkbBinding:  xkbBinding,
		}
		binding.SeatData[seat] = data
		xkbBinding.SetUserData(data)
	}

	wm.ManagementQueue = append(wm.ManagementQueue, func(ctx context.Context, wm *WindowManager) {
		for _, binding := range k.Bindings {
			if seatData, ok := binding.SeatData[seat]; ok {
				seatData.XkbBinding.Enable()
			}
		}
	})
}

func (k *Keybindings) UninstallOnSeat(ctx context.Context, seat *Seat) {
	for i := range k.Bindings {
		binding := &k.Bindings[i]
		binding.SeatData[seat].XkbBinding.Destroy()
		delete(binding.SeatData, seat)
	}
}
