package core

import (
	"context"
	"errors"
	"strings"
	"time"
)

type nativeReadRequest struct {
	sequence int64
	cancel   context.CancelFunc
	updated  time.Time
}

func validNativeRead(input nativeInput) bool {
	return input.Sequence > 0 && len(input.Session) > 0 && len(input.Session) <= 128 &&
		strings.IndexFunc(input.Session, func(r rune) bool {
			return !(r >= '0' && r <= '9' || r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' || strings.ContainsRune("-_:.", r))
		}) < 0
}

func (engine *nativeEngine) beginRead(ctx context.Context, input nativeInput) (context.Context, func(), error) {
	if !validNativeRead(input) {
		return nil, nil, errors.New("请求标记无效")
	}
	engine.readMu.Lock()
	defer engine.readMu.Unlock()
	// 并发读满额时排队等空位，不直接报错整页死：导入大配置后
	// 首页分类/列表/继续观看/预载/探活叠加很容易冲过 16，
	// 旧代码直接回「正在处理的请求较多」给用户。等待期间同
	// session 新请求超车或 cancelRead 都会让本请求以取消退出；
	// ctx 到期（分发层 60s）同样退出，不无限等。
	for {
		engine.prepareReadsLocked()
		previous := engine.reads[input.Session]
		if input.Sequence <= previous.sequence {
			return nil, nil, context.Canceled
		}
		if engine.readCount < 16 {
			if previous.cancel != nil {
				previous.cancel()
			}
			break
		}
		engine.readMu.Unlock()
		select {
		case <-ctx.Done():
			engine.readMu.Lock()
			return nil, nil, ctx.Err()
		case <-time.After(50 * time.Millisecond):
		}
		engine.readMu.Lock()
	}
	work, cancel := context.WithCancel(ctx)
	engine.reads[input.Session] = nativeReadRequest{sequence: input.Sequence, cancel: cancel, updated: time.Now()}
	engine.readCount++
	finish := func() {
		cancel()
		engine.readMu.Lock()
		defer engine.readMu.Unlock()
		engine.readCount--
		if request := engine.reads[input.Session]; request.sequence == input.Sequence {
			request.cancel, request.updated = nil, time.Now()
			engine.reads[input.Session] = request
		}
	}
	return work, finish, nil
}

func (engine *nativeEngine) prepareReadsLocked() {
	if engine.reads == nil {
		engine.reads = map[string]nativeReadRequest{}
	}
	for key, request := range engine.reads {
		if request.cancel == nil && time.Since(request.updated) > 15*time.Minute {
			delete(engine.reads, key)
		}
	}
	// 会话表封顶：已完成会话只留作超车判定，满了淘汰最旧的
	// 已完成项给新会话让位，不因历史会话堆积拒绝新请求。
	for len(engine.reads) >= 128 {
		oldestKey := ""
		var oldest time.Time
		for key, request := range engine.reads {
			if request.cancel != nil {
				continue
			}
			if oldestKey == "" || request.updated.Before(oldest) {
				oldestKey, oldest = key, request.updated
			}
		}
		if oldestKey == "" {
			break
		}
		delete(engine.reads, oldestKey)
	}
}

func (engine *nativeEngine) cancelRead(input nativeInput) {
	if !validNativeRead(input) {
		return
	}
	engine.readMu.Lock()
	defer engine.readMu.Unlock()
	engine.prepareReadsLocked()
	previous := engine.reads[input.Session]
	if input.Sequence < previous.sequence {
		return
	}
	if previous.cancel != nil {
		previous.cancel()
	}
	if len(engine.reads) < 128 || previous.sequence > 0 {
		engine.reads[input.Session] = nativeReadRequest{sequence: input.Sequence, updated: time.Now()}
	}
}
