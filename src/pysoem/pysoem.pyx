# Copyright 2021 Benjamin Partzsch
#
# This file is part of the PySOEM project and licenced under the MIT license.
# Check the license terms in the LICENSE file.
#
# PySOEM is a Cython wrapper for the Simple Open EtherCAT Master (SOEM) library
# (https://github.com/OpenEtherCATsociety/SOEM).
#
# EtherCAT is a registered trademark of Beckhoff Automation GmbH.
#
#
"""PySOEM is a Cython wrapper for the SOEM library."""

#
# This will result in the creation of the `pysoem.pysoem` module.
#

cimport cpysoem

import sys
import logging
import collections
import time
import contextlib
import warnings
import threading

from cpython.mem cimport PyMem_Malloc, PyMem_Realloc, PyMem_Free
from cpython.bytes cimport PyBytes_FromString, PyBytes_FromStringAndSize
from libc.stdint cimport int8_t, int16_t, int32_t, int64_t, uint8_t, uint16_t, uint32_t, uint64_t
from libc.string cimport memcpy, memset
from cpython.ref cimport Py_INCREF, Py_DECREF

logger = logging.getLogger(__name__)


NONE_STATE = cpysoem.EC_STATE_NONE
INIT_STATE = cpysoem.EC_STATE_INIT
PREOP_STATE = cpysoem.EC_STATE_PRE_OP
BOOT_STATE = cpysoem.EC_STATE_BOOT
SAFEOP_STATE = cpysoem.EC_STATE_SAFE_OP
OP_STATE = cpysoem.EC_STATE_OPERATIONAL
STATE_ACK = cpysoem.EC_STATE_ACK
STATE_ERROR = cpysoem.EC_STATE_ERROR

ECT_REG_WD_DIV = 0x0400
ECT_REG_WD_TIME_PDI = 0x0410
ECT_REG_WD_TIME_PROCESSDATA = 0x0420
ECT_REG_FMMU0 = 0x0600
ECT_REG_SM0 = 0x0800
ECT_REG_SM1 = ECT_REG_SM0 + 0x08

ECT_COEDET_SDO       = 0x01
ECT_COEDET_SDOINFO   = 0x02
ECT_COEDET_PDOASSIGN = 0x04
ECT_COEDET_PDOCONFIG = 0x08
ECT_COEDET_UPLOAD    = 0x10
ECT_COEDET_SDOCA     = 0x20

cdef class CdefTimeouts:

    cdef cpysoem.Ttimeouts* _t

    def __cinit__(self):
        self._t = &cpysoem.soem_timeouts

    @property
    def ret(self) -> int:
        return self._t.ret

    @ret.setter
    def ret(self, value: int):
        self._t.ret = value

    @property
    def safe(self) -> int:
        return self._t.safe

    @safe.setter
    def safe(self, value: int):
        self._t.safe = value

    @property
    def eeprom(self) -> int:
        return self._t.eeprom

    @eeprom.setter
    def eeprom(self, value: int):
        self._t.eeprom = value

    @property
    def tx_mailbox(self) -> int:
        return self._t.tx_mailbox

    @tx_mailbox.setter
    def tx_mailbox(self, value: int):
        self._t.tx_mailbox = value

    @property
    def rx_mailbox(self) -> int:
        return self._t.rx_mailbox

    @rx_mailbox.setter
    def rx_mailbox(self, value: int):
        self._t.rx_mailbox = value

    @property
    def state(self) -> int:
        return self._t.state

    @state.setter
    def state(self, value: int):
        self._t.state = value

cdef class CdefSettings:

    cdef public CdefTimeouts timeouts
    cdef public cpysoem.boolean always_release_gil

    def __init__(self):
        self.timeouts = CdefTimeouts()
        self.always_release_gil = False

settings = CdefSettings()


cdef class OperationCounter:
    """Thread-safe counter that signals when count reaches zero."""
    
    cdef int _count
    cdef object _lock
    cdef object _zero_event
    
    def __init__(self):
        self._count = 0
        self._lock = threading.Lock()
        self._zero_event = threading.Event()
        self._zero_event.set()  # Initially zero
    
    def increment(self):
        """Increment counter, clear event if transitioning from 0."""
        with self._lock:
            if self._count == 0:
                self._zero_event.clear()
            self._count += 1
    
    def decrement(self):
        """Decrement counter, set event if reaching 0."""
        with self._lock:
            self._count -= 1
            if self._count == 0:
                self._zero_event.set()
    
    def wait_for_zero(self, timeout=None):
        """Wait until count reaches zero. Returns True if zero, False on timeout."""
        return self._zero_event.wait(timeout)
    
    def reset(self):
        """Reset counter to zero and set event."""
        with self._lock:
            self._count = 0
            self._zero_event.set()

cpdef enum ec_datatype:
    ECT_BOOLEAN         = 0x0001,
    ECT_INTEGER8        = 0x0002,
    ECT_INTEGER16       = 0x0003,
    ECT_INTEGER32       = 0x0004,
    ECT_UNSIGNED8       = 0x0005,
    ECT_UNSIGNED16      = 0x0006,
    ECT_UNSIGNED32      = 0x0007,
    ECT_REAL32          = 0x0008,
    ECT_VISIBLE_STRING  = 0x0009,
    ECT_OCTET_STRING    = 0x000A,
    ECT_UNICODE_STRING  = 0x000B,
    ECT_TIME_OF_DAY     = 0x000C,
    ECT_TIME_DIFFERENCE = 0x000D,
    ECT_DOMAIN          = 0x000F,
    ECT_INTEGER24       = 0x0010,
    ECT_REAL64          = 0x0011,
    ECT_INTEGER64       = 0x0015,
    ECT_UNSIGNED24      = 0x0016,
    ECT_UNSIGNED64      = 0x001B,
    ECT_BIT1            = 0x0030,
    ECT_BIT2            = 0x0031,
    ECT_BIT3            = 0x0032,
    ECT_BIT4            = 0x0033,
    ECT_BIT5            = 0x0034,
    ECT_BIT6            = 0x0035,
    ECT_BIT7            = 0x0036,
    ECT_BIT8            = 0x0037

cdef struct CdefMasterSettings:
    int* sdo_read_timeout
    int* sdo_write_timeout

def find_adapters():
    """Create a list of available network adapters.

    Returns:
        list[Adapter]: Each element of the list has a name an desc attribute.

    """
    cdef cpysoem.ec_adaptert* _ec_adapter = cpysoem.ec_find_adapters()
    Adapter = collections.namedtuple('Adapter', ['name', 'desc'])
    adapters = []
    while not _ec_adapter == NULL:
        adapters.append(Adapter(_ec_adapter.name.decode('utf8'), _ec_adapter.desc))
        _ec_adapter = _ec_adapter.next
    return adapters


@contextlib.contextmanager
def open(ifname):
    """Context manager function to create a Master object.

    .. versionadded:: 1.1.0
    """
    master = Master()
    master.open(ifname)
    yield master
    master.close()


def al_status_code_to_string(code):
    """Look up text string that belongs to AL status code.
    
    Args:
        arg1 (uint16): AL status code as defined in EtherCAT protocol.
    
    Returns:
        str: A verbal description of status code
    
    """
    return cpysoem.ec_ALstatuscode2string(code).decode('utf8');


class Master(CdefMaster):
    """Representing a logical EtherCAT master device.

    For each network interface you can have a Master instance.

    Attributes:
        slaves: Gets a list of the slaves found during config_init. The slave instances are of type :class:`CdefSlave`.
        sdo_read_timeout: timeout for SDO read access for all slaves connected
        sdo_write_timeout: timeout for SDO write access for all slaves connected
        always_release_gil : true to always release the GIL
    """
    pass


cdef enum:
    EC_MAXSLAVE = 200
    EC_MAXGROUP = 2
    EC_MAXEEPBITMAP = 128
    EC_MAXEEPBUF = EC_MAXEEPBITMAP * 32
    EC_MAXMAPT = 8
    EC_IOMAPSIZE = 4096

cdef class CdefMaster:
    """Representing a logical EtherCAT master device.
    
    Please do not use this class directly, but the class Master instead.
    Master is a typical Python object, with all it's benefits over
    cdef classes. For example you can add new attributes dynamically.
    """

    cdef cpysoem.ec_slavet        _ec_slave[EC_MAXSLAVE]
    cdef int                      _ec_slavecount
    cdef cpysoem.ec_groupt        _ec_group[EC_MAXGROUP]
    cdef cpysoem.uint8            _ec_esibuf[EC_MAXEEPBUF]
    cdef cpysoem.uint32           _ec_esimap[EC_MAXEEPBITMAP]
    cdef cpysoem.ec_eringt        _ec_elist
    cdef cpysoem.ec_idxstackT     _ec_idxstack
    cdef cpysoem.ec_SMcommtypet   _ec_SMcommtype[EC_MAXMAPT]
    cdef cpysoem.ec_PDOassignt    _ec_PDOassign[EC_MAXMAPT]
    cdef cpysoem.ec_PDOdesct      _ec_PDOdesc[EC_MAXMAPT]
    cdef cpysoem.ec_eepromSMt     _ec_SM
    cdef cpysoem.ec_eepromFMMUt   _ec_FMMU
    cdef cpysoem.boolean          _EcatError
    cdef cpysoem.int64            _ec_DCtime
    cdef cpysoem.ecx_portt        _ecx_port
    cdef cpysoem.ecx_redportt     _ecx_redport

    cdef cpysoem.ecx_contextt _ecx_contextt
    cdef char io_map[EC_IOMAPSIZE]
    cdef CdefMasterSettings _settings
    cdef public int sdo_read_timeout
    cdef public int sdo_write_timeout
    cdef public cpysoem.boolean always_release_gil
    cdef readonly cpysoem.boolean context_initialized
    cdef object _active_ops_counter
    cdef cpysoem.boolean _closing

    state = property(_get_state, _set_state)
    expected_wkc  = property(_get_expected_wkc)
    dc_time = property(_get_dc_time)
    manual_state_change = property(_get_manual_state_change, _set_manual_state_change)

    def __cinit__(self):
        self._ecx_contextt.port = &self._ecx_port
        self._ecx_contextt.slavelist = &self._ec_slave[0]
        self._ecx_contextt.slavecount = &self._ec_slavecount
        self._ecx_contextt.maxslave = EC_MAXSLAVE
        self._ecx_contextt.grouplist = &self._ec_group[0]
        self._ecx_contextt.maxgroup = EC_MAXGROUP
        self._ecx_contextt.esibuf = &self._ec_esibuf[0]
        self._ecx_contextt.esimap = &self._ec_esimap[0]
        self._ecx_contextt.esislave = 0
        self._ecx_contextt.elist = &self._ec_elist
        self._ecx_contextt.idxstack = &self._ec_idxstack
        self._EcatError = 0
        self._ecx_contextt.ecaterror = &self._EcatError
        self._ecx_contextt.DCtime = &self._ec_DCtime
        self._ecx_contextt.SMcommtype = &self._ec_SMcommtype[0]
        self._ecx_contextt.PDOassign = &self._ec_PDOassign[0]
        self._ecx_contextt.PDOdesc = &self._ec_PDOdesc[0]
        self._ecx_contextt.eepSM = &self._ec_SM
        self._ecx_contextt.eepFMMU = &self._ec_FMMU
        self._ecx_contextt.FOEhook = NULL
        self._ecx_contextt.manualstatechange = 0
        
        self.slaves = None
        self.sdo_read_timeout = 700000
        self.sdo_write_timeout = 700000
        self.always_release_gil = settings.always_release_gil
        self._settings.sdo_read_timeout = &self.sdo_read_timeout
        self._settings.sdo_write_timeout = &self.sdo_write_timeout
        self.context_initialized = False
        self._active_ops_counter = OperationCounter()
        self._closing = False
        
    def open(self, ifname, ifname_red=None):
        """Initialize and open network interface.

        On Linux the name of the interface is the same as usd by the system, e.g. ``eth0``, and as displayed by
        ``ip addr``.

        On Windows the names of the interfaces look like ``\\Device\\NPF_{1D123456-1E12-1C12-12F1-1234E123453B}``.
        Finding the kind of name that SOEM expects is not straightforward. The most practical way is to use the
        :func:`~find_adapters` method to find your available interfaces.

        Args:
            ifname(str): Interface name.
            ifname_red(:obj:`str`, optional): Interface name of the second network interface card for redundancy.
                Put to None if not used.
        
        Raises:
            ConnectionError: When the specified interface dose not exist or
                you have no permission to open the interface
        """
        if ifname_red is None:
            ret_val = cpysoem.ecx_init(&self._ecx_contextt, ifname.encode('utf8'))
        else:
            ret_val = cpysoem.ecx_init_redundant(&self._ecx_contextt, &self._ecx_redport, ifname.encode('utf8'), ifname_red.encode('utf8'))
        if ret_val == 0:
            raise ConnectionError('could not open interface {}'.format(ifname))

        self.context_initialized = True
        self._closing = False
        self._active_ops_counter.reset()

    @contextlib.contextmanager
    def _operation_context(self):
        """Context manager for guarding operations that require the context to be open.
        
        Checks that context is initialized and not closing, increments active operation counter 
        on entry, decrements on exit (even if exception occurs).
        Raises NetworkInterfaceNotOpenError if not initialized, RuntimeError if closing.
        """
        if not self.context_initialized:
            raise NetworkInterfaceNotOpenError("SOEM Network interface is not initialized or has been closed. Call Master.open() first")
        if self._closing:
            raise RuntimeError("SOEM context is closing and cannot accept new operations")
        
        self._active_ops_counter.increment()
        try:
            yield
        finally:
            self._active_ops_counter.decrement()

    cdef int __config_init_nogil(self, uint8_t usetable):
        """Enumerate and init all slaves without GIL.
        
        Args:
            usetable (uint8_t): True when using configtable to init slaves, False otherwise.
        """
        cdef int ret_val
        
        Py_INCREF(self)
        with nogil:
            ret_val = cpysoem.ecx_config_init(&self._ecx_contextt, usetable)
        Py_DECREF(self)
        
        return ret_val

    cpdef cpysoem.boolean check_release_gil(self, release_gil):
        """Checks if the GIL should be released.

        Args:
            release_gil (boolean): True if the GIL should be released, False otherwise.
        """
        if release_gil is not None:
            return release_gil
        return self.always_release_gil
        
    def config_init(self, usetable=False, *, release_gil=None):
        """Enumerate and init all slaves.
        
        Args:
            usetable (bool): True when using configtable to init slaves, False otherwise.
            release_gil (:obj:`bool`, optional): True to initialize the slaves releasing the GIL. Defaults to False.
        
        Returns:
            int: Working counter of slave discover datagram = number of slaves found, -1 when no slave is connected
        """
        release_gil = self.check_release_gil(release_gil)
        cdef int ret_val
        with self._operation_context():
            self.slaves = []
            
            if release_gil:
                ret_val = self.__config_init_nogil(usetable)
            else:
                ret_val = cpysoem.ecx_config_init(&self._ecx_contextt, usetable)

            if ret_val > 0:
              for i in range(self._ec_slavecount):
                  self.slaves.append(self._get_slave(i))
            return ret_val
        
    def _validate_group(self, group):
        if isinstance(group, bool) or not isinstance(group, int) or not 0 <= group < EC_MAXGROUP:
            raise ValueError(f"Invalid group {group}. Group must be between 0 and {EC_MAXGROUP - 1}.")
        return group

    def config_map(self, group=0):
        """Map all slaves PDOs in IO map.

        Args:
            group: Process-data group to map. Defaults to group 0.
        
        Returns:
            int: IO map size (sum of all PDO in an out data)
        """
        group = self._validate_group(group)
        cdef _CallbackData cd
        with self._operation_context():
            # ecx_config_map_group returns the actual IO map size (not an error value), expect the value to be less than EC_IOMAPSIZE
            ret_val = cpysoem.ecx_config_map_group(&self._ecx_contextt, &self.io_map, group)
            # check for exceptions raised in the config functions
            for slave in self.slaves:
                cd = slave._cd
                if cd.exc_raised:
                    raise cd.exc_info[0], cd.exc_info[1], cd.exc_info[2]
            logger.debug('io map size: {}'.format(ret_val))
            # raise an exception if one or more mailbox errors occured within ecx_config_map_group call
            error_list = self._collect_mailbox_errors()
            if len(error_list) > 0:
                raise ConfigMapError(error_list)
            return ret_val
        
    def config_overlap_map(self, group=0):
        """Map all slaves PDOs to overlapping IO map.

        Args:
            group: Process-data group to map. Defaults to group 0.
        
        Returns:
            int: IO map size (sum of all PDO in an out data)
        """
        group = self._validate_group(group)
        cdef _CallbackData cd
        with self._operation_context():
            # ecx_config_map_group returns the actual IO map size (not an error value), expect the value to be less than EC_IOMAPSIZE
            ret_val = cpysoem.ecx_config_overlap_map_group(&self._ecx_contextt, &self.io_map, group)
            # check for exceptions raised in the config functions
            for slave in self.slaves:
                cd = slave._cd
                if cd.exc_raised:
                    raise cd.exc_info[0],cd.exc_info[1],cd.exc_info[2]
            logger.debug('io map size: {}'.format(ret_val))
            # raise an exception if one or more mailbox errors occured within ecx_config_overlap_map_group call
            error_list = self._collect_mailbox_errors()
            if len(error_list) > 0:
                raise ConfigMapError(error_list)

            return ret_val

    def _collect_mailbox_errors(self):
        # collect SDO or mailbox errors that occurred during PDO configuration read in ecx_config_map_group
        error_list = []
        cdef cpysoem.ec_errort err
        while cpysoem.ecx_poperror(&self._ecx_contextt, &err):
            if err.Etype == cpysoem.EC_ERR_TYPE_SDO_ERROR:
                error_list.append(SdoError(err.Slave,
                                           err.Index,
                                           err.SubIdx,
                                           err.AbortCode, cpysoem.ec_sdoerror2string(err.AbortCode).decode('utf8')))
            elif err.Etype == cpysoem.EC_ERR_TYPE_MBX_ERROR:
                error_list.append(MailboxError(err.Slave,
                                               err.ErrorCode,
                                               cpysoem.ec_mbxerror2string(err.ErrorCode).decode('utf8')))
            elif err.Etype == cpysoem.EC_ERR_TYPE_PACKET_ERROR:
                error_list.append(PacketError(err.Slave,
                                              err.ErrorCode))
            else:
                error_list.append(Exception('unexpected error'))
        return error_list
        
    def config_dc(self):
        """Locate DC slaves, measure propagation delays.
        
        Returns:
            bool: if slaves are found with DC
        """
        with self._operation_context():
            return cpysoem.ecx_configdc(&self._ecx_contextt)
        
    def close(self):
        """Close the network interface.
        
        Signals that no new operations should start and waits for any in-flight operations 
        to complete before closing. Uses a timeout of 5 seconds; logs a warning if timeout occurs.
        """
        self._closing = True
        
        # Wait for all active operations to complete
        timeout = 5.0
        if not self._active_ops_counter.wait_for_zero(timeout=timeout):
            logger.warning("Timeout waiting for active SOEM operations to complete during close(). "
                          "There may be threads still accessing the context. Proceeding with close anyway.")
        
        # ecx_close returns nothing
        self.context_initialized = False
        cpysoem.ecx_close(&self._ecx_contextt)
        self._closing = False
        

    def read_state(self):
        """Read all slaves states.
        
        Returns:
            int: lowest state found
        """
        with self._operation_context():
            return cpysoem.ecx_readstate(&self._ecx_contextt)
        
    def write_state(self):
        """Write all slaves state.
        
        The function does not check if the actual state is changed.
        
        Returns:
            int: Working counter or EC_NOFRAME
        """
        with self._operation_context():
            return cpysoem.ecx_writestate(&self._ecx_contextt, 0)
        
    cdef uint16_t __state_check_nogil(self, uint16_t expected_state, int timeout):
        """Check actual slave state without GIL."""
        cdef uint16_t result

        Py_INCREF(self)
        with nogil:
            result = cpysoem.ecx_statecheck(&self._ecx_contextt, 0, expected_state, timeout)
        Py_DECREF(self)

        return result

    def state_check(self, int expected_state, timeout=50000, *, release_gil=None):
        """Check actual slave state.
        
        This is a blocking function.
        To refresh the state of all slaves read_state() should be called
        
        Args:
            expected_state (int): Requested state
            timeout (int): Timeout value in us
            release_gil (:obj:`bool`, optional): True to wait for the state releasing the GIL,
                so that other threads, like a process data thread, keep running. Defaults to False.
        
        Returns:
            int: Requested state, or found state after timeout
        """
        release_gil = self.check_release_gil(release_gil)
        with self._operation_context():
            if release_gil:
                return self.__state_check_nogil(expected_state, timeout)
            return cpysoem.ecx_statecheck(&self._ecx_contextt, 0, expected_state, timeout)

    cdef int __send_processdata_nogil(self, cpysoem.uint8 group):
        """Transmit processdata to slaves without GIL."""
        cdef int result
        
        Py_INCREF(self)
        with nogil:
            result = cpysoem.ecx_send_processdata_group(&self._ecx_contextt, group)
        Py_DECREF(self)
        
        return result
        
    def send_processdata(self, *, group=0, release_gil=None):
        """Transmit processdata to slaves.
        
        Uses LRW, or LRD/LWR if LRW is not allowed (blockLRW).
        Both the input and output processdata are transmitted.
        The outputs with the actual data, the inputs have a placeholder.
        The inputs are gathered with the receive processdata function.
        In contrast to the base LRW function this function is non-blocking.
        If the processdata does not fit in one datagram, multiple are used.
        In order to recombine the slave response, a stack is used.

        Args:
            group (int): Process-data group. Defaults to group 0.
            release_gil (:obj:`bool`, optional): True to transmit processdata releasing the GIL. Defaults to False.
        
        Returns:
            int: >0 if processdata is transmitted, might only by 0 if config map is not configured properly
        """
        group = self._validate_group(group)
        release_gil = self.check_release_gil(release_gil)
        with self._operation_context():
            if release_gil:
                return self.__send_processdata_nogil(group)
            return cpysoem.ecx_send_processdata_group(&self._ecx_contextt, group)

    cdef int __send_overlap_processdata_nogil(self, cpysoem.uint8 group):
        """Transmit overlap processdata to slaves without GIL."""
        cdef int result
        Py_INCREF(self)
        with nogil:
            result = cpysoem.ecx_send_overlap_processdata_group(&self._ecx_contextt, group)
        Py_DECREF(self)

        return result

    def send_overlap_processdata(self, *, group=0, release_gil=None):
        """Transmit overlap processdata to slaves.

        Args:
            group (int): Process-data group. Defaults to group 0.
            release_gil (:obj:`bool`, optional): True to transmit processdata releasing the GIL.
        
        Returns:
            int: >0 if processdata is transmitted, might only by 0 if config map is not configured properly
        """
        group = self._validate_group(group)
        release_gil = self.check_release_gil(release_gil)
        with self._operation_context():
            if release_gil:
                return self.__send_overlap_processdata_nogil(group)
            return cpysoem.ecx_send_overlap_processdata_group(&self._ecx_contextt, group)

    cdef int __receive_processdata_nogil(self, cpysoem.uint8 group, int timeout):
        """Receive processdata from slaves without GIL.
        
        Args:
            timeout (int): Timeout in us.
        """
        cdef int result
        
        Py_INCREF(self)
        with nogil:
            result = cpysoem.ecx_receive_processdata_group(&self._ecx_contextt, group, timeout)
        Py_DECREF(self)
        
        return result
    
    def receive_processdata(self, timeout=2000, *, group=0, release_gil=None):
        """Receive processdata from slaves.

        Second part from send_processdata().
        Received datagrams are recombined with the processdata with help from the stack.
        If a datagram contains input processdata it copies it to the processdata structure.

        Args:
            timeout (int): Timeout in us.
            group (int): Process-data group. Defaults to group 0.
            release_gil (:obj:`bool`, optional): True to receive processdata releasing the GIL. Defaults to False.
        Returns
            int: Working Counter
        """
        group = self._validate_group(group)
        release_gil = self.check_release_gil(release_gil)
        with self._operation_context():
            if release_gil:
                return self.__receive_processdata_nogil(group, timeout)
            return cpysoem.ecx_receive_processdata_group(&self._ecx_contextt, group, timeout)
    
    def _get_slave(self, int pos):
        if pos < 0:
            raise IndexError('requested slave device is not available')
        if pos >= self._ec_slavecount:
            raise IndexError('requested slave device is not available')
        ethercat_slave = CdefSlave(pos+1)
        ethercat_slave._master = self
        ethercat_slave._ecx_contextt = &self._ecx_contextt
        ethercat_slave._ec_slave = &self._ec_slave[pos+1] # +1 as _ec_slave[0] is reserved
        ethercat_slave._the_masters_settings = &self._settings
        return ethercat_slave
        
    def _get_state(self):
        """Can be used to check if all slaves are in Operational state, or to request a new state for all slaves.

        Make sure to call write_state(), once a new state for all slaves was set.
        """
        return self._ec_slave[0].state

    def _set_state(self, value):
        self._ec_slave[0].state = value
    
    def _get_expected_wkc(self, group=0):
        """Calculate the expected Working Counter for a process-data group.

        The ``expected_wkc`` property calls this getter without an argument and
        therefore continues to return the group-0 value.

        Args:
            group: Process-data group. Defaults to group 0.
        """
        group = self._validate_group(group)
        return (self._ec_group[group].outputsWKC * 2) + self._ec_group[group].inputsWKC

    def get_expected_wkc(self, group=0):
        """Calculate the expected process-data Working Counter for a group.

        Args:
            group: Process-data group. Defaults to group 0.

        .. versionadded:: 1.1.14
        """
        return self._get_expected_wkc(group)
    
    def _get_dc_time(self):
        """DC time in ns required to synchronize the EtherCAT cycle with SYNC0 cycles.

        Note EtherCAT cycle here means the call of send_processdata and receive_processdata."""
        return self._ec_DCtime
    
    def _set_manual_state_change(self, int manual_state_change):
        """Set manualstatechange variable in context.
        
        Flag to control legacy automatic state change or manual state change in functions
        config_init() and config_map()
        Flag value == 0 is legacy automatic state
        Flag value != 0 and states must be handled manually
        Args:
            manual_state_change (int): The manual state change flag.

        .. versionadded:: 1.0.5
        """
        self._ecx_contextt.manualstatechange = manual_state_change

    def _get_manual_state_change(self):        
        return self._ecx_contextt.manualstatechange

        
        
class SdoError(Exception):
    """Sdo read or write abort
    
    Attributes:
        slave_pos (int): position of the slave
        abort_code (int): specified sdo abort code
        desc (str): error description
    """
    
    def __init__(self, slave_pos, index, subindex, abort_code, desc):
        self.slave_pos = slave_pos
        self.index = index
        self.subindex = subindex
        self.abort_code = abort_code
        self.desc = desc

class Emergency(Exception):
    """Emergency message.

    Attributes:
        slave_pos (int): position of the slave
        error_code (int): error code
        error_reg (int): error register
        b1 (int): data byte [0]
        w1 (int): data bytes [1,2]
        w2 (int): data bytes [3,4]
    """

    def __init__(self, slave_pos, error_code, error_reg, b1, w1, w2):
        self.slave_pos = slave_pos
        self.error_code = error_code
        self.error_reg = error_reg
        self.b1 = b1
        self.w1 = w1
        self.w2 = w2

    def __str__(self):
        b1w1w2_bytes = bytes([self.b1]) + self.w1.to_bytes(length=2, byteorder='little') + self.w2.to_bytes(length=2, byteorder='little')
        b1w1w2_str = ','.join(format(x, '02x') for x in b1w1w2_bytes)
        return f'Slave {self.slave_pos}:  {self.error_code:04x}, {self.error_reg:02x}, ({b1w1w2_str})'


class SdoInfoError(Exception):
    """Errors during Object directory info read
    
    Attributes:
        message (str): error message
    """

    def __init__(self, message):
        self.message = message


class MailboxError(Exception):
    """Errors in mailbox communication
    
    Attributes:
        slave_pos (int): position of the slave
        error_code (int): error code
        desc (str): error description
    """

    def __init__(self, slave_pos, error_code, desc):
        self.slave_pos = slave_pos
        self.error_code = error_code
        self.desc = desc


class PacketError(Exception):
    """Errors related to mailbox communication 
    
    Attributes:
        slave_pos (int): position of the slave
        error_code (int): error code
        message (str): error message
        desc (str): error description
    """

    # based on the comments in the soem code
    _code_desc = {
      1: 'Unexpected frame returned',
      3: 'Data container too small for type',
    }
    
    def __init__(self, slave_pos, error_code):
        self.slave_pos = slave_pos
        self.error_code = error_code
        
    def _get_desc(self):
        return self._code_desc[self.error_code]

    desc = property(_get_desc)


class ConfigMapError(Exception):
    """Errors during Object directory info read
    
    Attributes:
        error_list (str): a list of exceptions of type MailboxError or SdoError
    """

    def __init__(self, error_list):
        self.error_list = error_list


class EepromError(Exception):
    """EEPROM access error
    
    Attributes:
        message (str): error message
    """

    def __init__(self, message):
        self.message = message

class FoeError(Exception):
    """Errors during File over EtherCAT operations
    
    Attributes:
        slave_pos (int): position of the slave
        error_code (int): error code
        desc (str): error description
    """

    def __init__(self, slave_pos, error_code, desc):
        self.slave_pos = slave_pos
        self.error_code = error_code
        self.desc = desc
        
    def __str__(self):
        return f"Slave {self.slave_pos}: FoE Error 0x{self.error_code:x} - {self.desc}"

class WkcError(Exception):
    """Working counter error.

    Attributes:
        message (str): error message
        wkc (int): Working counter
    """

    def __init__(self, message=None, wkc=None):
        self.message = message
        self.wkc = wkc

class NetworkInterfaceNotOpenError(Exception):
    """Error when a master or slave method is used and the context has not been initialized."""
    pass


cdef class _CallbackData:
    cdef:
        object slave
        object func
        object exc_raised
        object exc_info


class SiiOffset:
    """Item offsets in SII general section."""
    # Took it from ethercattype.h but no type was given.
    MAN = 0x0008
    ID = 0x000A
    REV = 0x000B
    BOOT_RX_MBX = 0x0014
    BOOT_TX_MBX = 0x0016
    STD_RX_MBX = 0x0018
    STD_TX_MBX = 0x001A
    MBX_PROTO = 0x001C


cdef enum:
    EC_TIMEOUTRXM = 700000
    STATIC_SDO_READ_BUFFER_SIZE = 256


cdef class CdefSlave:
    """Represents a slave device

    Do not use this class in application code. Instances are created
    by a Master instance on a successful config_init(). They then can be 
    obtained by slaves list
    """
    cdef readonly CdefMaster _master
    cdef cpysoem.ecx_contextt* _ecx_contextt
    cdef cpysoem.ec_slavet* _ec_slave
    cdef CdefMasterSettings* _the_masters_settings
    cdef int _pos # keep in mind that first slave has pos 1  
    cdef public _CallbackData _cd
    cdef cpysoem.ec_ODlistt _ex_odlist
    cdef public _emcy_callbacks

    name = property(_get_name)
    man = property(_get_eep_man)
    id = property(_get_eep_id)
    rev = property(_get_eep_rev)
    config_func = property(_get_PO2SOconfig, _set_PO2SOconfig)
    setup_func = property(_get_PO2SOconfigEx, _set_PO2SOconfigEx)
    state = property(_get_state, _set_state)
    group = property(_get_group, _set_group)
    input = property(_get_input)
    output = property(_get_output, _set_output)
    al_status = property(_get_al_status)
    is_lost = property(_get_is_lost, _set_is_lost)
    od = property(_get_od)

    def __init__(self, pos):
        self._pos = pos
        self._cd = _CallbackData()
        self._cd.slave = self
        self._emcy_callbacks = []

    def _get_group(self):
        """Return the SOEM process-data group assigned to this slave."""
        return self._ec_slave.group

    def _set_group(self, group):
        """Assign this slave to a process-data group before mapping PDOs.

        Args:
            group: Process-data group index.

        Raises:
            ValueError: If the group index is outside PySOEM's configured range.
        """
        group = self._master._validate_group(group)
        with self._master._operation_context():
            self._ec_slave.group = group

    def dc_sync(self, act, sync0_cycle_time, sync0_shift_time=0, sync1_cycle_time=None):
        """Activate or deactivate SYNC pulses at the slave.

         Args:
            act (bool): True = active, False = deactivate
            sync0_cycle_time (int): Cycltime SYNC0 in ns
            sync0_shift_time (int): Optional SYNC0 shift time in ns
            sync1_cycle_time (int): Optional cycltime for SYNC1 in ns. This time is a delta time in relation to SYNC0.
                                    If CylcTime1 = 0 then SYNC1 fires at the same time as SYNC0.
        """
        with self._master._operation_context():
            if sync1_cycle_time is None:
                cpysoem.ecx_dcsync0(self._ecx_contextt, self._pos, act, sync0_cycle_time, sync0_shift_time)
            else:
                cpysoem.ecx_dcsync01(self._ecx_contextt, self._pos, act, sync0_cycle_time, sync1_cycle_time, sync0_shift_time) 

    cdef int __sdo_read_nogil(self, uint16_t index, uint8_t subindex, int8_t ca, int* size_inout, unsigned char* pbuf):
        """Read a CoE object without GIL.
        
        Args:
            index (int): Index of the object.
            subindex (int): Subindex of the object.
            ca (:obj:`bool`): complete access.
            size_inout (int): size in bytes of parameter buffer.
            pbuf (unsigned char*): pointer to parameter buffer.
        """
        cdef int result
        
        Py_INCREF(self)
        with nogil:
            result = cpysoem.ecx_SDOread(self._ecx_contextt, self._pos, index, subindex, ca, size_inout, pbuf, self._the_masters_settings.sdo_read_timeout[0])
        Py_DECREF(self)
        
        return result

    def sdo_read(self, index, uint8_t subindex, int size=0, ca=False, *, release_gil=None):
        """Read a CoE object.

        When leaving out the size parameter, objects up to 256 bytes can be read.
        If the size of the object is expected to be bigger, increase the size parameter.

        Args:
            index (int): Index of the object.
            subindex (int): Subindex of the object.
            size (:obj:`int`, optional): The size of the reading buffer.
            ca (:obj:`bool`, optional): complete access.
            release_gil (:obj:`bool`, optional): True to read a CoE object releasing the GIL. Defaults to False.

        Returns:
            bytes: The content of the sdo object.

        Raises:
            SdoError: if write fails, the exception includes the SDO abort code  
            MailboxError: on errors in the mailbox protocol
            PacketError: on packet level error
            WkcError: if working counter is not higher than 0, the exception includes the working counter
        """
        cdef unsigned char* pbuf
        cdef uint8_t std_buffer[STATIC_SDO_READ_BUFFER_SIZE]
        cdef int size_inout
        cdef int result
        cdef cpysoem.ec_errort err
        
        release_gil = self._master.check_release_gil(release_gil=release_gil)
        if self._ecx_contextt == NULL:
            raise UnboundLocalError()

        with self._master._operation_context():
            if size == 0:
                pbuf = std_buffer
                size_inout = STATIC_SDO_READ_BUFFER_SIZE
            else:
                pbuf = <unsigned char*>PyMem_Malloc((size)*sizeof(unsigned char))
                size_inout = size
            
            if pbuf == NULL:
                raise MemoryError()
            
            if release_gil:
                result = self.__sdo_read_nogil(index, subindex, ca, &size_inout, pbuf)
            else:
                result = cpysoem.ecx_SDOread(self._ecx_contextt, self._pos, index, subindex, ca,
                                                  &size_inout, pbuf, self._the_masters_settings.sdo_read_timeout[0])

            while cpysoem.ecx_poperror(self._ecx_contextt, &err):
                assert err.Slave == self._pos

                if (err.Etype == cpysoem.EC_ERR_TYPE_EMERGENCY) and (len(self._emcy_callbacks) > 0):
                    self._on_emergency(&err)
                else:
                    if pbuf != std_buffer:
                        PyMem_Free(pbuf)
                    self._raise_exception(&err)

            if not result > 0:
                if pbuf != std_buffer:
                        PyMem_Free(pbuf)
                raise WkcError(wkc=result)

            try:
                return PyBytes_FromStringAndSize(<char*>pbuf, size_inout)
            finally:
                if pbuf != std_buffer:
                    PyMem_Free(pbuf)

    cdef int __sdo_write_nogil(self, uint16_t index, uint8_t subindex, int8_t ca, int size, bytes data):
        """Write to a CoE object without GIL.
        
        Args:
            index (int): Index of the object.
            subindex (int): Subindex of the object.
            ca (:obj:`bool`): complete access.
            size (int): size of the data to be written.
            data (bytes): data to be written to the object.
        """
        cdef int result
        cdef unsigned char* c_data = <unsigned char*> data

        Py_INCREF(self)
        with nogil:
            result = cpysoem.ecx_SDOwrite(self._ecx_contextt, self._pos, index, subindex, ca, size, c_data, self._the_masters_settings.sdo_write_timeout[0])
        Py_DECREF(self)
        
        return result
            
    def sdo_write(self, index, uint8_t subindex, bytes data, ca=False, *, release_gil=None):
        """Write to a CoE object.
        
        Args:
            index (int): Index of the object.
            subindex (int): Subindex of the object.
            data (bytes): data to be written to the object.
            ca (:obj:`bool`, optional): complete access.
            release_gil (:obj:`bool`, optional): True to write to a CoE object releasing the GIL. Defaults to False.

        Raises:
            SdoError: if write fails, the exception includes the SDO abort code  
            MailboxError: on errors in the mailbox protocol
            PacketError: on packet level error
            WkcError: if working counter is not higher than 0, the exception includes the working counter
        """
        cdef int size = len(data)
        cdef int result
        cdef cpysoem.ec_errort err
        
        release_gil = self._master.check_release_gil(release_gil=release_gil)

        with self._master._operation_context():
            if release_gil:
                result = self.__sdo_write_nogil(index, subindex, ca, size, data)
            else:
                result = cpysoem.ecx_SDOwrite(self._ecx_contextt, self._pos, index, subindex, ca,
                                                   size, <unsigned char*>data, self._the_masters_settings.sdo_write_timeout[0])
            
            while(cpysoem.ecx_poperror(self._ecx_contextt, &err)):
                if (err.Etype == cpysoem.EC_ERR_TYPE_EMERGENCY) and (len(self._emcy_callbacks) > 0):
                    self._on_emergency(&err)
                else:
                    self._raise_exception(&err)

            if not result > 0:
                raise WkcError(wkc=result)

    def mbx_receive(self):
        """Read out the slaves out mailbox - to check for emergency messages.

        .. versionadded:: 1.0.4

        :return: Work counter
        :rtype: int
        :raises Emergency: if an emergency message was received
        """
        cdef cpysoem.ec_mbxbuft buf
        cdef int wkt
        cdef cpysoem.ec_errort err
        
        with self._master._operation_context():
            cpysoem.ec_clearmbx(&buf)
            wkt = cpysoem.ecx_mbxreceive(self._ecx_contextt, self._pos, &buf, 0)

            if cpysoem.ecx_poperror(self._ecx_contextt, &err):
                if (err.Etype == cpysoem.EC_ERR_TYPE_EMERGENCY) and (len(self._emcy_callbacks) > 0):
                    self._on_emergency(&err)
                else:
                    self._raise_exception(&err)

            return wkt
        
    def write_state(self):
        """Write slave state.

        Note: The function does not check if the actual state is changed.
        """
        with self._master._operation_context():
            return cpysoem.ecx_writestate(self._ecx_contextt, self._pos)
        
    cdef uint16_t __state_check_nogil(self, uint16_t expected_state, int timeout):
        """Wait for the slave to reach the requested state without GIL."""
        cdef uint16_t result

        Py_INCREF(self)
        with nogil:
            result = cpysoem.ecx_statecheck(self._ecx_contextt, self._pos, expected_state, timeout)
        Py_DECREF(self)

        return result

    def state_check(self, int expected_state, timeout=2000, *, release_gil=None):
        """Wait for the slave to reach the state that was requested.

        Args:
            expected_state (int): Requested state
            timeout (int): Timeout value in us
            release_gil (:obj:`bool`, optional): True to wait for the state releasing the GIL,
                so that other threads, like a process data thread, keep running. Defaults to False.

        Returns:
            int: Requested state, or found state after timeout
        """
        release_gil = self._master.check_release_gil(release_gil=release_gil)
        with self._master._operation_context():
            if release_gil:
                return self.__state_check_nogil(expected_state, timeout)
            return cpysoem.ecx_statecheck(self._ecx_contextt, self._pos, expected_state, timeout)
        
    def reconfig(self, timeout=500):
        """Reconfigure slave.

        :param timeout: local timeout
        :return: Slave state
        :rtype: int
        """
        with self._master._operation_context():
            return cpysoem.ecx_reconfig_slave(self._ecx_contextt, self._pos, timeout)

    def clear_pdo_mapping(self, timeout=2000):
        """Clear this slave's PDO SyncManagers and FMMUs while preserving mailbox SMs.

        The slave must be in INIT or PREOP. Cached SyncManager descriptors are retained so
        ``Master.config_map()`` can restore the PDO mapping later.

        :param timeout: timeout for each register write, in microseconds
        :raises RuntimeError: if the slave is not in INIT or PREOP
        :raises WkcError: if a register write fails
        
        .. versionadded:: 1.1.14
        """
        with self._master._operation_context():
            cpysoem.ecx_readstate(self._ecx_contextt)
            state = self._ec_slave.state & 0x0F
            if state not in (cpysoem.EC_STATE_INIT, cpysoem.EC_STATE_PRE_OP):
                raise RuntimeError("Slave must be in INIT or PREOP state to clear its PDO mapping.")

            sm_size = sizeof(cpysoem.ec_smt)
            for sm_index in range(cpysoem.EC_MAXSM):
                if self._ec_slave.SMtype[sm_index] in (3, 4):
                    self._fpwr(
                        ECT_REG_SM0 + sm_index * sm_size,
                        bytes(sm_size),
                        timeout,
                    )

            fmmu_size = sizeof(cpysoem.ec_fmmut)
            for fmmu_index in range(cpysoem.EC_MAXFMMU):
                self._fpwr(
                    ECT_REG_FMMU0 + fmmu_index * fmmu_size,
                    bytes(fmmu_size),
                    timeout,
                )
                memset(&self._ec_slave.FMMU[fmmu_index], 0, fmmu_size)

            self._ec_slave.FMMUunused = 0
            self._ec_slave.inputs = NULL
            self._ec_slave.outputs = NULL
            self._ec_slave.Ibytes = 0
            self._ec_slave.Obytes = 0
            self._ec_slave.Istartbit = 0
            self._ec_slave.Ostartbit = 0
        
    def recover(self, timeout=500):
        """Recover slave.

        :param timeout: local timeout
        :return: >0 if successful
        :rtype: int
        """
        with self._master._operation_context():
            return cpysoem.ecx_recover_slave(self._ecx_contextt, self._pos, timeout)
        
    def eeprom_read(self, int word_address, timeout=20000):
        """Read 4 byte from EEPROM

        Default timeout: 20000 us

        Args:
            word_address (int): EEPROM address to read from
            timeout (:obj:`int`, optional): Timeout value in us

        Returns:
            bytes: EEPROM data
        """
        cdef uint32_t tmp
        with self._master._operation_context():
            tmp = cpysoem.ecx_readeeprom(self._ecx_contextt, self._pos, word_address, timeout)
        return PyBytes_FromStringAndSize(<char*>&tmp, 4)
        
    def eeprom_write(self, int word_address, bytes data, timeout=20000):
        """Write 2 byte (1 word) to EEPROM

        Default timeout: 20000 us
        
        Args:
            word_address (int): EEPROM address to write to
            data (bytes): data (only 2 bytes are allowed)
            timeout (:obj:`int`, optional): Timeout value in us

        Raises:
            EepromError: if write fails
            AttributeError: if data size is not 2
        """
        cdef uint16_t tmp
        cdef int result
        if not len(data) == 2:
            raise AttributeError()
        memcpy(<char*>&tmp, <unsigned char*>data, 2)
        with self._master._operation_context():
            result = cpysoem.ecx_writeeeprom(self._ecx_contextt, self._pos, word_address, tmp, timeout)
        if not result > 0:
            raise EepromError('EEPROM write error')

    cdef int __foe_write_nogil(self, str filename, uint32_t password, int size, bytes data, int timeout):
        """Write given data to device using FoE without GIL.

        Args:
            filename (string): name of the target file.
            password (uint32_t): password for the target file, accepted range: 0 to 2^32 - 1.
            size (int): size of the file buffer.
            data (bytes): data.
            timeout (int): Timeout value in us.
        """
        cdef int result
        cdef bytes encoded_filename = filename.encode('utf-8')
        cdef char* c_filename = encoded_filename
        cdef unsigned char* c_data = <unsigned char*> data

        Py_INCREF(self)
        with nogil:
            result = cpysoem.ecx_FOEwrite(self._ecx_contextt, self._pos, c_filename, password, size, c_data, timeout)
        Py_DECREF(self)
        
        return result

    def foe_write(self, filename, password, bytes data, timeout = 200000, *, release_gil=None):
        """ Write given data to device using FoE

        Args:
            filename (string): name of the target file
            password (int): password for the target file, accepted range: 0 to 2^32 - 1
            data (bytes): data
            timeout (int): Timeout value in us
            release_gil (:obj:`bool`, optional): True to FoE write releasing the GIL. Defaults to False.
        """
        cdef int result
        cdef int size = len(data)
        cdef cpysoem.ec_errort err

        release_gil = self._master.check_release_gil(release_gil=release_gil)
        # error handling
        if self._ecx_contextt == NULL:
            raise UnboundLocalError()

        with self._master._operation_context():
            if release_gil:
                result = self.__foe_write_nogil(filename, password, size, data, timeout)
            else:
                result = cpysoem.ecx_FOEwrite(self._ecx_contextt, self._pos, filename.encode('utf8'), password, size, <unsigned char*>data, timeout)

            # error handling
            if cpysoem.ecx_poperror(self._ecx_contextt, &err):
                assert err.Slave == self._pos
                self._raise_exception(&err)

            self._check_foe_result(result)

            return result

    cdef int __foe_read_nogil(self, str filename, uint32_t password, int size_inout, unsigned char* pbuf, int timeout):
        """Read given filename from device using FoE without GIL.

        Args:
            filename (string): name of the target file.
            password (int): password for target file
            size_inout (int): size in bytes of file buffer.
            pbuf (unsigned char*): data.
            timeout (int): Timeout value in us.
        """
        cdef int result
        cdef bytes encoded_filename = filename.encode('utf-8')
        cdef char* c_filename = encoded_filename

        Py_INCREF(self)
        with nogil:
            result = cpysoem.ecx_FOEread(self._ecx_contextt, self._pos, c_filename, password, &size_inout, pbuf, timeout)
        Py_DECREF(self)

        return result

    def foe_read(self, filename, password, size, timeout = 200000, *, release_gil=None):
        """Read given filename from device using FoE

        Args:
            filename (string): name of the target file
            password (int): password for target file
            size (int): maximum file size
            timeout (int): Timeout value in us
            release_gil (:obj:`bool`, optional): True to FoE write releasing the GIL. Defaults to False.
        """
        cdef unsigned char* pbuf
        cdef int size_inout
        cdef int result
        cdef cpysoem.ec_errort err

        release_gil = self._master.check_release_gil(release_gil=release_gil)
        if self._ecx_contextt == NULL:
            raise UnboundLocalError()

        with self._master._operation_context():
            # prepare call of c function
            pbuf = <unsigned char*>PyMem_Malloc((size)*sizeof(unsigned char))
            if pbuf == NULL:
                raise MemoryError()

            # Initialize buffer to zeros to prevent stale data if read operation fails early
            memset(pbuf, 0, size*sizeof(unsigned char))
            size_inout = size

            try:
                if release_gil:
                    result = self.__foe_read_nogil(filename, password, size_inout, pbuf, timeout)
                else:
                    result = cpysoem.ecx_FOEread(self._ecx_contextt, self._pos, filename.encode('utf8'), password, &size_inout, pbuf, timeout)

                # error handling
                if cpysoem.ecx_poperror(self._ecx_contextt, &err):
                    assert err.Slave == self._pos
                    self._raise_exception(&err)

                self._check_foe_result(result)

                return PyBytes_FromStringAndSize(<char*>pbuf, size_inout)
            finally:
                PyMem_Free(pbuf)

    def amend_mbx(self, mailbox, start_address, size):
        """Change the start address and size of a mailbox.

        Note that the slave must me in INIT state to do that.

        :param str mailbox: Ether 'out', or 'in' to specify which mailbox to update.
        :param int start_address: New start address for the mailbox.
        :param int size: New size of the mailbox.

        .. versionadded:: 1.0.6
        """
        with self._master._operation_context():
            fpwr_timeout_us = 4000
            if mailbox == 'out':
                # Clear the slaves mailbox configuration.
                self._fpwr(ECT_REG_SM0, bytes(sizeof(self._ec_slave.SM[0])))
                self._ec_slave.SM[0].StartAddr = start_address
                self._ec_slave.SM[0].SMlength = size
                self._ec_slave.mbx_wo = start_address
                self._ec_slave.mbx_l = size
                # Update the slaves mailbox configuration.
                self._fpwr(ECT_REG_SM0,
                           PyBytes_FromStringAndSize(<char*>&self._ec_slave.SM[0], sizeof(self._ec_slave.SM[0])),
                           fpwr_timeout_us)
            elif mailbox == 'in':
                # Clear the slaves mailbox configuration.
                self._fpwr(ECT_REG_SM1, bytes(sizeof(self._ec_slave.SM[1])))
                self._ec_slave.SM[1].StartAddr = start_address
                self._ec_slave.SM[1].SMlength = size
                self._ec_slave.mbx_ro = start_address
                self._ec_slave.mbx_rl = size
                # Update the slaves mailbox configuration.
                self._fpwr(ECT_REG_SM1,
                           PyBytes_FromStringAndSize(<char*>&self._ec_slave.SM[1], sizeof(self._ec_slave.SM[1])),
                           fpwr_timeout_us)
            else:
                raise AttributeError()

    def set_watchdog(self, wd_type, wd_time_ms):
        """Change the watchdog time of the PDI or Process Data watchdog.

        .. warning:: This is experimental.

        :param str wd_type: Ether 'pdi', or 'processdata' to specify the watchdog time to be updated.
        :param float wd_time_ms: Watchdog time in ms.

        At the default watchdog time divider the precision is 0.1 ms.

        .. versionadded:: 1.0.6
        """
        with self._master._operation_context():
            fprd_fpwr_timeout_us = 4000
            wd_type_to_reg_map = {
                'pdi': ECT_REG_WD_TIME_PDI,
                'processdata': ECT_REG_WD_TIME_PROCESSDATA,
            }
            if wd_type not in wd_type_to_reg_map.keys():
                raise AttributeError()
            wd_time_ms_limit = self.get_max_watchdog_time()
            if wd_time_ms > wd_time_ms_limit:
                raise AttributeError('wd_time_ms is limited to {} ms'.format(wd_time_ms_limit))

            wd_div_ns = self._get_watchdog_divider_ns()
            wd_time_reg = int((wd_time_ms*1000000.0) / wd_div_ns)

            self._fpwr(wd_type_to_reg_map[wd_type],
                       wd_time_reg.to_bytes(2, byteorder='little', signed=False),
                       fprd_fpwr_timeout_us)
            
            actual_wd_time_ms = wd_time_reg * wd_div_ns / 1000000.0

            if actual_wd_time_ms != wd_time_ms:
                warnings.warn(f'The actual set watchdog time ({actual_wd_time_ms} ms) differs from the requested watchdog time ({wd_time_ms} ms) due to resolution limits of the hardware!', UserWarning)

    def get_watchdog(self, wd_type):
        """Get the watchdog time of the PDI or Process Data watchdog.

        :param str wd_type: Either 'pdi', or 'processdata' to specify the watchdog time to be read.

        Returns:
            float: The watchdog time in ms.
        """
        fprd_fpwr_timeout_us = 4000
        wd_type_to_reg_map = {
            'pdi': ECT_REG_WD_TIME_PDI,
            'processdata': ECT_REG_WD_TIME_PROCESSDATA,
        }
        if wd_type not in wd_type_to_reg_map.keys():
            raise AttributeError()
        wd_div_ns = self._get_watchdog_divider_ns()
        wd_time_reg = int.from_bytes(self._fprd(wd_type_to_reg_map[wd_type], 2, fprd_fpwr_timeout_us),
                                        byteorder='little',
                                        signed=False)
        wd_time_ms = wd_time_reg * wd_div_ns / 1000000.0
        return wd_time_ms

    def _get_watchdog_divider_ns(self):
        fprd_fpwr_timeout_us = 4000
        wd_div_reg = int.from_bytes(self._fprd(ECT_REG_WD_DIV, 2, fprd_fpwr_timeout_us),
                                    byteorder='little',
                                    signed=False)
        wd_div_ns = 40 * (wd_div_reg + 2)
        return wd_div_ns

    def get_max_watchdog_time(self):
        """Get the maximum watchdog timeout.
        
        Returns:
            float: The maximum watchdog timeout in ms.
        
        """
        wd_div_ns = self._get_watchdog_divider_ns()
        wd_time_ms_limit = 0xFFFF * wd_div_ns / 1000000.0
        return wd_time_ms_limit

    def add_emergency_callback(self, callback):
        """Get notified on EMCY messages from this slave.

        :param callback:
            Callable which must take one argument of an
            :class:`~Emergency` instance.
        """
        with self._master._operation_context():
            self._emcy_callbacks.append(callback)

    cdef _on_emergency(self, cpysoem.ec_errort* emcy):
        """Notify all emergency callbacks that an emergency message
        was received.

        :param emcy: Emergency object.
        """
        emergency_msg = Emergency(emcy.Slave, 
                               emcy.ErrorCode,
                               emcy.ErrorReg,
                               emcy.b1,
                               emcy.w1,
                               emcy.w2)
        for callback in self._emcy_callbacks:
            callback(emergency_msg)

    def _disable_complete_access(self):
        """Helper function that stops config_map() from using "complete access" for SDO requests for this device.

        This should only be used if your device has issues handling complete access requests but the CoE details of the
        SII tells that SDO complete access is supported by the device. If you need this function something is wrong
        with your device and you should contact the manufacturer about this issue.

        .. warning:: This is experimental.

        .. versionadded:: 1.1.3
        """
        self._ec_slave.CoEdetails &= ~ECT_COEDET_SDOCA

    def _fprd(self, int address, int size, timeout_us=2000):
        """Send and receive of the FPRD cmd primitive (Configured Address Physical Read)."""
        cdef unsigned char* data
        data = <unsigned char*>PyMem_Malloc(size)
        cdef int wkc = cpysoem.ecx_FPRD(self._ecx_contextt.port, self._ec_slave.configadr, address, size, data, timeout_us)
        if wkc != 1:
            PyMem_Free(data)
            raise WkcError()
        try:
            return PyBytes_FromStringAndSize(<char*>data, size)
        finally:
            PyMem_Free(data)

    def _fpwr(self, int address, bytes data, timeout_us=2000):
        """Send and receive of the FPWR cmd primitive (Configured Address Physical Write)."""
        cdef int wkc = cpysoem.ecx_FPWR(self._ecx_contextt.port, self._ec_slave.configadr, address, <int>len(data), <unsigned char*>data, timeout_us)
        if wkc != 1:
            raise WkcError()

    cdef _check_foe_result(self, int result):
        if result < 0:
            if result == -cpysoem.EC_ERR_TYPE_FOE_ERROR:
                raise FoeError(self._pos, result, "General FoE error")
            elif result == -cpysoem.EC_ERR_TYPE_FOE_BUF2SMALL:
                raise FoeError(self._pos, result, "Buffer too small for file content")
            elif result == -cpysoem.EC_ERR_TYPE_FOE_PACKETNUMBER:
                raise FoeError(self._pos, result, "Packet number error")
            elif result == -cpysoem.EC_ERR_TYPE_FOE_FILE_NOTFOUND:
                raise FoeError(self._pos, result, "File not found or access denied")
            elif result == -cpysoem.EC_ERR_TYPE_PACKET_ERROR:
                raise FoeError(self._pos, result, "Unexpected packet received")
            else:
                raise FoeError(self._pos, result, "Unknown FoE error")
        if result == 0:
            raise WkcError(wkc=result)

    cdef _raise_exception(self, cpysoem.ec_errort* err):
        if err.Etype == cpysoem.EC_ERR_TYPE_SDO_ERROR:
            raise SdoError(err.Slave,
                           err.Index,
                           err.SubIdx,
                           err.AbortCode,
                           cpysoem.ec_sdoerror2string(err.AbortCode).decode('utf8'))
        elif err.Etype == cpysoem.EC_ERR_TYPE_EMERGENCY:
            warnings.warn('This way of catching emergency messages is deprecated, use the add_emergency_callback() function!', FutureWarning)
            raise Emergency(err.Slave,
                            err.ErrorCode,
                            err.ErrorReg,
                            err.b1,
                            err.w1,
                            err.w2)
        elif err.Etype == cpysoem.EC_ERR_TYPE_MBX_ERROR:
            raise MailboxError(err.Slave,
                               err.ErrorCode,
                               cpysoem.ec_mbxerror2string(err.ErrorCode).decode('utf8'))
        elif err.Etype == cpysoem.EC_ERR_TYPE_PACKET_ERROR:
            raise PacketError(err.Slave,
                              err.ErrorCode)
        else:
            raise Exception('unexpected error, Etype: {}'.format(err.Etype))
    
    def _get_name(self):
        """Name of the slave, read out from the slaves SII during config_init."""
        return (<bytes>self._ec_slave.name).decode('utf8')
    
    def _get_eep_man(self):
        """Vendor ID of the slave, read out from the slaves SII during config_init."""
        return self._ec_slave.eep_man
    
    def _get_eep_id(self):
        """Product Code of the slave, read out from the slaves SII during config_init."""
        return self._ec_slave.eep_id
    
    def _get_eep_rev(self):
        """Revision Number of the slave, read out from the slaves SII during config_init."""
        return self._ec_slave.eep_rev
        
    def _get_PO2SOconfig(self):
        """Slaves callback function that is called during config_map.
        
        When the state changes from Pre-Operational state to Operational state."""
        if not self._ec_slave.user:
            return None

        return <object>self._ec_slave.user

    def _get_PO2SOconfigEx(self):
        """Alternative callback function that is called during config_map.

        More precisely the function is called during the transition from Pre-Operational to Safe-Operational state.
        Use this instead of the config_func. The difference is that the callbacks signature is fn(CdefSlave: slave).

        .. versionadded:: 1.1.0
        """
        if not self._ec_slave.user:
            return None

        return <object>self._ec_slave.user
    
    def _set_PO2SOconfig(self, value):
        self._cd.func = value
        self._ec_slave.user = <void*>self._cd
        if value is None:
            self._ec_slave.PO2SOconfig = NULL
        else:
            self._ec_slave.PO2SOconfig = _xPO2SOconfig

    def _set_PO2SOconfigEx(self, value):
        self._cd.func = value
        self._ec_slave.user = <void*>self._cd
        if value is None:
            self._ec_slave.PO2SOconfig = NULL
        else:
            self._ec_slave.PO2SOconfig = _xPO2SOconfigEx

    def _get_state(self):
        """Request a new state.

        After a new state has been set, `write_state` must be called.
        """
        return self._ec_slave.state

    def _set_state(self, value):
        self._ec_slave.state = value

    def _get_input(self):
        if self._ec_slave.inputs == NULL:
            return b""
        num_bytes = self._ec_slave.Ibytes
        if (self._ec_slave.Ibytes == 0 and self._ec_slave.Ibits > 0):
            num_bytes = 1
        return PyBytes_FromStringAndSize(<char*>self._ec_slave.inputs, num_bytes)

    def _get_output(self):
        if self._ec_slave.outputs == NULL:
            return b""
        num_bytes = self._ec_slave.Obytes
        if (self._ec_slave.Obytes == 0 and self._ec_slave.Obits > 0):
            num_bytes = 1
        return PyBytes_FromStringAndSize(<char*>self._ec_slave.outputs, num_bytes)

    def _set_output(self, bytes value):
        if self._ec_slave.outputs == NULL:
            raise RuntimeError("PDO mapping is not configured for this slave.")
        memcpy(<char*>self._ec_slave.outputs, <char*>value, len(value))
    
    def _get_al_status(self):
        return self._ec_slave.ALstatuscode
    
    def _get_is_lost(self):
        return self._ec_slave.islost

    def _set_is_lost(self, value):
        self._ec_slave.islost = value
    
    def _get_od(self):
        logger.debug('ecx_readODlist()')
        cdef int result = cpysoem.ecx_readODlist(self._ecx_contextt, self._pos, &self._ex_odlist)
        if not result > 0:
            raise SdoInfoError('Sdo List Info read failed')
        
        coe_objects = []
        for i in range(self._ex_odlist.Entries):
            coe_object = CdefCoeObject(i)
            coe_object._ecx_context = self._ecx_contextt
            coe_object._ex_odlist = &self._ex_odlist
            coe_objects.append(coe_object)
            
        return coe_objects



cdef class CdefCoeObject:
    """Object info for objects in the object dictionary.

    Do not create instances of this class, you get instances of this type by the CdefSlave.od property.
    """
    cdef cpysoem.ecx_contextt* _ecx_context
    cdef cpysoem.ec_ODlistt* _ex_odlist
    cdef int _item
    cdef cpysoem.boolean _is_description_read
    cdef cpysoem.boolean _are_entries_read
    cdef cpysoem.ec_OElistt _ex_oelist

    index = property(_get_index)
    data_type = property(_get_data_type)
    name = property(_get_name)
    object_code = property(_get_object_code)
    entries = property(_get_entries)
    bit_length = property(_get_bit_length)
    obj_access = property(_get_obj_access)
    
    def __init__(self, int item):
        self._item = item
        self._is_description_read = False
        self._are_entries_read = False
        
    def _read_description(self):
        cdef int result
        if not self._is_description_read:
          logger.debug('ecx_readODdescription()')
          result = cpysoem.ecx_readODdescription(self._ecx_context, self._item, self._ex_odlist)
          if not result > 0:
              raise SdoInfoError('Sdo Object Info read failed')
          self._is_description_read = True
          
    def _read_entries(self):
        cdef int result
        if not self._are_entries_read:
            logger.debug('ecx_readOE()')
            result = cpysoem.ecx_readOE(self._ecx_context, self._item, self._ex_odlist, &self._ex_oelist)
            if not result > 0:
                raise SdoInfoError('Sdo ObjectEntry Info read failed')
            self._are_entries_read = True
            
    def _get_index(self):
        return self._ex_odlist.Index[self._item]
    
    def _get_data_type(self):
        self._read_description()
        return self._ex_odlist.DataType[self._item]
    
    def _get_object_code(self):
        self._read_description()
        return self._ex_odlist.ObjectCode[self._item]
        
    def _get_name(self):
        self._read_description()
        return self._ex_odlist.Name[self._item]
    
    def _get_entries(self):
        self._read_description()
        self._read_entries()
        
        if self._ex_odlist.MaxSub[self._item] == 0:
            return []
        else:
            entries = []
            for i in range(self._ex_odlist.MaxSub[self._item]+1):
                entry = CdefCoeObjectEntry(i)
                entry._ex_oelist = &self._ex_oelist
                entries.append(entry)
            return entries
    
    def _get_bit_length(self):
        cdef int sum = 0
        self._read_description()
        self._read_entries()
        if self._ex_odlist.MaxSub[self._item] == 0:
            return self._ex_oelist.BitLength[0]
        else:
            for i in range(self._ex_odlist.MaxSub[self._item]+1):
                sum += self._ex_oelist.BitLength[i]
            return sum
    
    def _get_obj_access(self):
        # read functions to return correct value if no previous access to other variables is done
        self._read_description()
        self._read_entries()
        if self._ex_odlist.MaxSub[self._item] == 0:
            return self._ex_oelist.ObjAccess[0]
        else:
            return 0
        

cdef class CdefCoeObjectEntry:
    cdef cpysoem.ec_OElistt* _ex_oelist
    cdef int _item

    name = property(_get_name)
    data_type = property(_get_data_type)
    bit_length = property(_get_bit_length)
    obj_access = property(_get_obj_access)

    def __init__(self, int item):
        self._item = item
        
    def _get_name(self):            
        return self._ex_oelist.Name[self._item]

    def _get_data_type(self):
        return self._ex_oelist.DataType[self._item]

    def _get_bit_length(self):
        return self._ex_oelist.BitLength[self._item]
    
    def _get_obj_access(self):
        return self._ex_oelist.ObjAccess[self._item]
        

cdef int _xPO2SOconfig(cpysoem.uint16 slave, void* user) noexcept:
    cdef _CallbackData cd
    cd = <object>user
    cd.exc_raised = False
    try:
        (<object>cd.func)(slave-1)
    except:
        cd.exc_raised = True
        cd.exc_info = sys.exc_info()


cdef int _xPO2SOconfigEx(cpysoem.uint16 slave, void* user) noexcept:
    cdef _CallbackData cd
    cd = <object>user
    cd.exc_raised = False
    try:
        (<object>cd.func)(cd.slave)
    except:
        cd.exc_raised = True
        cd.exc_info = sys.exc_info()