pub fn add(a: i32, b: i32) -> i32 {
    a + b
}

#[cfg(test)]
mod tests {
    use super::add;

    #[test]
    fn adds() {
        assert_eq!(add(1, 1), 2);
    }

    #[test]
    fn broken() {
        assert_eq!(add(1, 1), 3);
    }

    #[test]
    #[ignore]
    fn later() {}

    // Fails on its first run and passes after, when FLAKY_MARK names a file.
    #[test]
    fn sometimes() {
        if let Ok(mark) = std::env::var("FLAKY_MARK") {
            if !std::path::Path::new(&mark).exists() {
                std::fs::write(&mark, "x").unwrap();
                panic!("first run");
            }
        }
    }

    mod table {
        #[test]
        fn zero() {
            assert_eq!(super::add(0, 0), 0);
        }
    }
}
