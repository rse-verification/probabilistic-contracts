-- | this solver uses a reduction to first order logic and solves this
-- problem using the MLTLConvertor tool with the "-smtlib" flag, which converts
-- the problem to smtlib format, then it calls z3 to solve it.
--
-- 'solve' checks one formula with new MLTLConvertor and Z3 processes. 'solveAll'
-- checks many formulas with several workers in parallel. Each check is
-- independent of the others: a "sat" or "unsat" from Z3 is an answer about that
-- formula alone, whichever worker or Z3 gives it, so the results are the same as
-- from checking the formulas one at a time with 'solve'.
module Solvers.MLTL.UsingSMT where

import           Control.Concurrent.Async (mapConcurrently)
import           Control.Exception (IOException, SomeException, evaluate, try)
import           Data.IORef        (IORef, atomicModifyIORef', newIORef)
import           Data.List         (nub, sortOn, stripPrefix)
import           Data.Maybe        (mapMaybe)
import           GHC.Conc          (getNumProcessors)
import           Solvers.Solver
import           Specs.MLTL
import           System.Exit       (ExitCode (..))
import           System.IO
import           System.Process
import           Text.Read         (readMaybe)

-- | Convert an MLTL formula to SMT-LIB format using MLTLConvertor
toSMTLIB :: Formula -> IO (Either String String)
toSMTLIB f = do
  (exitConvert, smtlib, convertErr) <- readProcessWithExitCode "MLTLConvertor" ["-smtlib", (show f)] ""
  pure $ case exitConvert of
    ExitFailure code ->
      Left $ "MLTLConvertor failed with code " ++ show code ++ "\n" ++ convertErr
    ExitSuccess -> Right smtlib

-- | Solve an MLTL formula by converting it to SMT-LIB and passing it to Z3
solve :: Formula -> IO SolverResult
solve f = do
  -- Step 1: Convert MLTL to SMT-LIB format using MLTLConvertor
  converted <- toSMTLIB f

  case converted of
    Left err -> pure $ Failed err
    Right smtlib -> do
      -- Step 2: Pass the SMT-LIB to Z3
      (exitZ3, out, err) <- readProcessWithExitCode "z3" ["-in"] smtlib

      case exitZ3 of
        ExitFailure code ->
          pure $ Failed $ "Z3 exited with code " ++ show code ++ "\nstderr: " ++ err
        ExitSuccess -> do
          parsed <- try (evaluate (parseOut "sat" "unsat" out)) :: IO (Either SomeException (Either String Bool))
          case parsed of
            Right (Right b) -> pure $ Completed b
            Right (Left msg) -> pure $ Failed $ "Unrecognized output from Z3:\n" ++ msg
            Left ex -> pure $ Failed $ "Exception while parsing Z3 output: " ++ show ex

-- | How each worker checks its formulas
data Session = External   -- ^ 'solve': new MLTLConvertor and Z3 processes per formula
             | Z3Process  -- ^ one Z3 process per worker, which lives until all formulas are done
             deriving (Eq, Show)

-- | The session and number of workers for a solver named "smt-external" or
-- "smt-pool", each optionally followed by ":N". Without N, the
-- number of workers is 'Nothing'.
parseSessionSolver :: String -> Maybe (Session, Maybe Int)
parseSessionSolver solver = case mapMaybe match sessions of
    [result] -> Just result
    _        -> Nothing
  where
    sessions = [("smt-external", External), ("smt-pool", Z3Process)]
    match (name, session) = case stripPrefix name solver of
      Just ""          -> Just (session, Nothing)
      Just (':' : n)   -> (\k -> (session, Just k)) <$> (readMaybe n >>= atLeastOne)
      _                -> Nothing
    atLeastOne k = if k >= 1 then Just k else Nothing

-- | Solve formulas using a number of workers in parallel. Without a number, there
-- is one worker per physical CPU core. Workers take the next formula from a
-- shared queue. The results are in the order of the formulas.
solveAll :: Session -> Maybe Int -> [Formula] -> IO [SolverResult]
solveAll session requested fs = do
  workers <- maybe physicalCores pure requested
  queue <- newIORef (zip [0 :: Int ..] fs)
  answers <- mapConcurrently (const (runWorker session queue)) [1 .. max 1 (min workers (length fs))]
  pure (map snd (sortOn fst (concat answers)))

-- | Take formulas from the queue until it is empty.
runWorker :: Session -> IORef [(Int, Formula)] -> IO [(Int, SolverResult)]
runWorker session queue = withSession (\check -> loop check [])
  where
    withSession = case session of
      External  -> \action -> action solve
      Z3Process -> withZ3Process
    next (item : rest) = (rest, Just item)
    next []            = ([], Nothing)
    loop check done = do
      item <- atomicModifyIORef' queue next
      case item of
        Nothing -> pure done
        Just (i, f) -> do
          result <- check f
          loop check ((i, result) : done)

-- | Printed by Z3 after each query, so that we know where its answer ends even
-- if the query made it print something unexpected.
endOfAnswer :: String
endOfAnswer = "<<end-of-answer>>"

-- | Run an action with a function that solves formulas using one Z3 process.
withZ3Process :: ((Formula -> IO SolverResult) -> IO r) -> IO r
withZ3Process action = do
  -- Z3 must not inherit the pipes of other workers' Z3 processes. Otherwise,
  -- closing a pipe here would not tell the Z3 at its other end, and we would not
  -- see the end of output from a Z3 that died. The process library creates the
  -- pipes close-on-exec (checked with process-1.6.25), so they are not
  -- inherited, and close_fds is not needed. It is also slow: it closes every
  -- possible file descriptor, up to the limit (ulimit -n), which can be in the
  -- hundreds of thousands. The case "only the first z3 dies" in
  -- scripts/test_mltl_backends.sh would hang if the pipes were inherited.
  let z3 = (proc "z3" ["-in"]) { std_in = CreatePipe, std_out = CreatePipe }
  -- On an exception, such as a timeout, this terminates Z3.
  withCreateProcess z3 $ \mIn mOut _ handle ->
    case (mIn, mOut) of
      (Just hIn, Just hOut) -> do
        result <- action (solveWith (\smtlib -> try (askZ3 hIn hOut smtlib)))
        -- Closing its input makes Z3 exit by itself. If Z3 has already died,
        -- closing fails on unwritten input, but the checks reported that.
        _ <- try (hClose hIn) :: IO (Either IOException ())
        _ <- waitForProcess handle
        pure result
      _ -> error "withZ3Process: process has no pipes"

-- | Send one query and return the lines Z3 prints in response. (reset) clears
-- all declarations and assertions left by the previous query.
askZ3 :: Handle -> Handle -> String -> IO [String]
askZ3 hIn hOut smtlib = do
  hPutStr hIn $ "(reset)\n" <> smtlib <> "\n(echo \"" <> endOfAnswer <> "\")\n"
  hFlush hIn
  readAnswer
  where
    readAnswer = do
      line <- hGetLine hOut
      if line == endOfAnswer
        then pure []
        else (line :) <$> readAnswer

-- | Solve one formula given a function that gets Z3's output lines for a query.
-- Only a single line "sat" or "unsat" counts as an answer; anything else is an
-- error.
solveWith :: (String -> IO (Either IOException [String])) -> Formula -> IO SolverResult
solveWith ask f = do
  converted <- toSMTLIB f
  case converted of
    Left err -> pure $ Failed err
    Right smtlib -> do
      answer <- ask smtlib
      pure $ case answer of
        Right ["sat"]   -> Completed True
        Right ["unsat"] -> Completed False
        Right other     -> Failed $ "Unrecognized output from Z3:\n" ++ unlines other
        Left ex         -> Failed $ "Lost contact with Z3: " ++ show ex

-- | The number of physical CPU cores, or of logical ones if that cannot be found.
-- On a CPU with two threads per core, Z3 checks gain little from the second.
physicalCores :: IO Int
physicalCores = do
  fromProc <- try (readFile "/proc/cpuinfo") :: IO (Either IOException String)
  found <- case fromProc of
    Right info | Just n <- cpuinfoCores info -> pure (Just n)
    _ -> do
      out <- try (readProcessWithExitCode "sysctl" ["-n", "hw.physicalcpu"] "")
               :: IO (Either IOException (ExitCode, String, String))
      pure $ case out of
        Right (ExitSuccess, n, _) -> readMaybe n >>= positive
        _                         -> Nothing
  maybe getNumProcessors pure found
  where
    positive n = if n >= 1 then Just n else Nothing
    -- distinct (physical id, core id) pairs, which x86 Linux lists per logical CPU
    cpuinfoCores info =
      let field name l = case break (== ':') l of
            (key, ':' : value) | words key == words name -> Just (unwords (words value))
            _                                            -> Nothing
          ids = [ (p, c) | block <- blocks (lines info)
                         , Just p <- [firstJust (field "physical id") block]
                         , Just c <- [firstJust (field "core id") block] ]
      in positive (length (nub ids))
    firstJust g = foldr (\l rest -> maybe rest Just (g l)) Nothing
    blocks ls = case break null ls of
      (b, [])       -> [b]
      (b, _ : rest) -> b : blocks rest
