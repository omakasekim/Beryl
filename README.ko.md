# Beryl

크래시 일관성 보장 단방향 추가 B-Tree 및 WAL 엔진 (Crash-Consistent Append-Only B-Tree & WAL Engine)

불변 Copy-on-Write (CoW) B-Tree와 결정론적 Write-Ahead Log (WAL)를 기반으로 구축된 임베디드 고성능 키-값 스토리지 엔진으로, Zig로 작성되었습니다.

[English Documentation](README.md)

## 아키텍처

- 지속성 CoW B-Tree: 모든 페이지 변경은 새로운 버전의 노드를 생성합니다. 아직 커밋되지 않은 트랜잭션 안에서 만들어진 페이지는 어떤 스냅샷에서도 도달할 수 없으므로 같은 트랜잭션의 후속 쓰기는 다시 복사하지 않고 제자리에서 갱신합니다. 커밋된 스냅샷은 이후 트랜잭션이 진행되어도 바뀌지 않습니다. 엔진은 스레드 안전하지 않으므로 한 번에 한 스레드에서만 사용하십시오.
- 결정론적 WAL 저널: 모든 변경 사항은 트리에 반영되기 전 길이 접두사(length-prefixed)와 CRC32 체크섬을 포함한 저널 레코드로 기록됩니다.
- 크래시 일관성 복구: 초기화 시 WAL을 스캔하여 레코드 무결성을 검증하고 커밋된 모든 트랜잭션을 재생하며, 미완료된 비정상 쓰기를 안전하게 폐기합니다. 0.4.0부터 재생 시 키와 값을 WAL 버퍼에서 바로 읽고(`WalReader.nextBorrowed`) B-Tree 페이지에 한 번만 복사합니다.
- 예측 가능한 메모리 할당: 아레나 얼로케이터 및 하드웨어 가상 메모리 페이지 경계와 일치하는 고정 크기 4096바이트 페이지를 기반으로 동작합니다.
- C-ABI 동적 라이브러리: SQLite나 RocksDB 같은 무거운 외부 의존성 없이 C, Rust, Python, Go 환경에 직접 임베딩할 수 있는 표준 공유 라이브러리 심볼을 노출합니다.

## 제한과 손상된 파일

- 키는 최대 64바이트, 값은 최대 192바이트입니다. 데이터베이스 전체가 메모리에 있으며 저장할 때마다 로그 전체를 씁니다.
- 마지막 레코드가 불완전하면 경고와 함께 버립니다. 손상된 부분 뒤에 유효한 레코드가 있거나 Beryl 파일이 아니면 열지 않고 파일을 그대로 둡니다.
- `put`, `delete`, `compact`는 `<데이터베이스>.lock`을 잠가 동시에 실행된 프로세스의 쓰기가 사라지지 않게 합니다.
- C에서는 `beryl_open`과 `beryl_save`로 파일을 열고 저장합니다.
- 종료 코드: 0 성공, 1 키 없음 또는 `verify`가 손상을 발견함, 2 오류.

## 데이터 모델 및 페이지 레이아웃

```
+-------------------------------------------------------------+
| Page Header (32 bytes)                                      |
| Magic (4B) | PageId (4B) | Generation (8B) | NumKeys (2B)   |
| IsLeaf (1B)| Reserved (9B)| CRC32 Checksum (4B)             |
+-------------------------------------------------------------+
| Ordered Key-Value Slots (up to 16 keys per 4KB node)        |
+-------------------------------------------------------------+
| Child Page Pointers (Internal nodes only: num_keys + 1)     |
+-------------------------------------------------------------+
```

## 빌드 및 테스트

```bash
# 단위 테스트 실행
zig build test

# 네이티브 바이너리 및 공유 라이브러리 빌드
zig build -Doptimize=ReleaseFast
```

## 라이선스

MIT License - Copyright (c) 2026 Jeong Hoon Kim
